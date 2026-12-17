use hbb_common::{
    anyhow::{anyhow, bail},
    config::Config,
    log, ResultType,
};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
#[cfg(target_os = "macos")]
use std::sync::Once;
use std::time::{Duration, Instant};

/// Host-side Auto Privacy Guard toggle ("Y" / "" = ON by default, "N" = OFF).
/// When enabled, incoming desktop remote sessions auto-enable local privacy shield
/// (custom wallpaper or black screen) and auto-lock the host screen on disconnect.
pub const OPTION_KAPI_PRIVACY_GUARD: &str = "kapi-privacy-guard";

/// Privacy display mode on supported desktop hosts ("wallpaper" / "" = wallpaper default, "black" = pure black screen).
pub const OPTION_KAPI_PRIVACY_DISPLAY_MODE: &str = "kapi-privacy-display-mode";

/// Selected privacy wallpaper preset ("default", "update", "terminal", "capy", "clock", "aurora", "custom").
pub const OPTION_KAPI_PRIVACY_WALLPAPER_PRESET: &str = "kapi-privacy-wallpaper-preset";

/// Optional absolute path to a user-selected local wallpaper image (PNG/JPG/JPEG/WebP/HEIC, <= 20 MiB).
/// Empty string renders the selected built-in KapiDesk vector privacy wallpaper preset.
pub const OPTION_KAPI_PRIVACY_WALLPAPER_PATH: &str = "kapi-privacy-wallpaper-path";

/// Host-local emergency exit hotkey preset during active Privacy Mode.
/// Valid values: "" / "ctrl+opt+cmd+p" (default), "ctrl+opt+cmd+esc", "ctrl+opt+cmd+x", "none".
pub const OPTION_KAPI_PRIVACY_EXIT_HOTKEY: &str = "kapi-privacy-exit-hotkey";

/// Whether ending a Privacy Guard / auto-unlocked session automatically locks the host screen
/// ("Y" / "" = ON by default, "N" = OFF, restoring the desktop after lifting the shield).
pub const OPTION_KAPI_PRIVACY_LOCK_ON_EXIT: &str = "kapi-privacy-lock-on-exit";

/// Opt-in macOS lock-screen auto-unlock toggle ("Y" / "").
/// Requires Privacy Guard enabled, a verified macOS Login Keychain password,
/// active Privacy Mode shield, and an authenticated owner Ed25519 connect ticket.
pub const OPTION_KAPI_AUTO_UNLOCK_ENABLED: &str = "kapi-auto-unlock-enabled";

/// Write-only command key intercepted by FFI/UI option handlers to verify and store
/// (non-empty) or delete (empty) the user's macOS login password in local Login Keychain.
/// MUST NEVER be persisted to Config::options / RustDesk2.toml or readable back.
pub const OPTION_KAPI_AUTO_UNLOCK_PASSWORD: &str = "kapi-auto-unlock-password";

/// Read-only status key returning "Y" if a verified auto-unlock password exists in
/// macOS Login Keychain, or "" otherwise. Never returns secret material.
pub const OPTION_KAPI_AUTO_UNLOCK_PASSWORD_SET: &str = "kapi-auto-unlock-password-set";

/// Sentinel details tag on PrivacyMode BackNotification so KapiDesk clients update
/// PrivacyModeState silently without popping an intrusive 3s blocking modal.
pub const KAPI_PRIVACY_SILENT_DETAILS: &str = "kapi_silent";

/// Sentinel details tag on BackNotification(PrvStateUnknown) emitted when macOS Keychain
/// auto-unlock failed or is in failure cooldown. Ignored by legacy clients; shown as a
/// lightweight non-blocking toast on updated KapiDesk clients.
pub const KAPI_AUTO_UNLOCK_FAILED_DETAILS: &str = "kapi_auto_unlock_failed";
pub const KAPI_AUTO_UNLOCK_COOLDOWN_DETAILS: &str = "kapi_auto_unlock_cooldown";

/// Session-common FFI bridge keys for remote lock-screen auto-unlock enrollment and state query.
/// Reuses existing `session_set_common` so Flutter/Rust ABI remains 100% unchanged.
pub const SESSION_COMMON_KEY_KAPI_REMOTE_AUTO_UNLOCK_ENROLL: &str =
    "kapi-remote-auto-unlock-enroll";
pub const SESSION_COMMON_KEY_KAPI_REMOTE_AUTO_UNLOCK_QUERY: &str =
    "kapi-remote-auto-unlock-query";

/// Stable `prompt_reason` values on `KapiRemoteAutoUnlockState`.
pub const KAPI_REMOTE_AUTO_UNLOCK_PROMPT_NOT_CONFIGURED: &str = "not_configured";
pub const KAPI_REMOTE_AUTO_UNLOCK_PROMPT_SAVED_PASSWORD_FAILED: &str = "saved_password_failed";

/// Stable machine-readable `error_code` values on `KapiRemoteAutoUnlockEnrollResponse`.
pub const ERR_REMOTE_UNLOCK_UNSUPPORTED_PLATFORM: &str = "unsupported_platform";
pub const ERR_REMOTE_UNLOCK_UNAUTHORIZED_SCOPE: &str = "unauthorized_scope";
pub const ERR_REMOTE_UNLOCK_PRELOGIN_UNSUPPORTED: &str = "prelogin_unsupported";
pub const ERR_REMOTE_UNLOCK_USERNAME_MISMATCH: &str = "username_mismatch";
pub const ERR_REMOTE_UNLOCK_EMPTY_PASSWORD: &str = "empty_password";
pub const ERR_REMOTE_UNLOCK_INVALID_PASSWORD: &str = "invalid_password";
pub const ERR_REMOTE_UNLOCK_COOLDOWN_ACTIVE: &str = "cooldown_active";
pub const ERR_REMOTE_UNLOCK_WRONG_PASSWORD: &str = "wrong_password";
pub const ERR_REMOTE_UNLOCK_KEYCHAIN_STORE_FAILED: &str = "keychain_store_failed";
pub const ERR_REMOTE_UNLOCK_OD_VERIFY_FAILED: &str = "od_verify_failed";
pub const ERR_REMOTE_UNLOCK_CONFIG_SYNC_FAILED: &str = "config_sync_failed";
pub const ERR_REMOTE_UNLOCK_PRIVACY_SHIELD_FAILED: &str = "privacy_shield_failed";
pub const ERR_REMOTE_UNLOCK_UNLOCK_TIMEOUT: &str = "unlock_timeout";
pub const ERR_REMOTE_UNLOCK_NOT_LOCKED: &str = "not_locked";
pub const ERR_REMOTE_UNLOCK_SUPERSEDED_SESSION: &str = "superseded_session";
pub const ERR_REMOTE_UNLOCK_SESSION_NOT_CONNECTED: &str = "session_not_connected";
pub const ERR_REMOTE_UNLOCK_INSECURE_SESSION: &str = "insecure_session";

pub const MAX_REMOTE_AUTO_UNLOCK_PASSWORD_BYTES: usize = 1024;
pub const MAX_REMOTE_AUTO_UNLOCK_REQUEST_ID_BYTES: usize = 128;
pub const REMOTE_ENROLL_MAX_QUICK_FAILURES: u32 = 3;
pub const REMOTE_ENROLL_COOLDOWN: Duration = Duration::from_secs(30);

pub const PRIVACY_DISPLAY_MODE_WALLPAPER: &str = "wallpaper";
pub const PRIVACY_DISPLAY_MODE_BLACK: &str = "black";

pub const PRIVACY_WALLPAPER_PRESET_DEFAULT: &str = "default";
pub const PRIVACY_WALLPAPER_PRESET_UPDATE: &str = "update";
pub const PRIVACY_WALLPAPER_PRESET_TERMINAL: &str = "terminal";
pub const PRIVACY_WALLPAPER_PRESET_CAPY: &str = "capy";
pub const PRIVACY_WALLPAPER_PRESET_CLOCK: &str = "clock";
pub const PRIVACY_WALLPAPER_PRESET_AURORA: &str = "aurora";
pub const PRIVACY_WALLPAPER_PRESET_CUSTOM: &str = "custom";

pub const PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_P: &str = "ctrl+opt+cmd+p";
pub const PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_ESC: &str = "ctrl+opt+cmd+esc";
pub const PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_X: &str = "ctrl+opt+cmd+x";
pub const PRIVACY_EXIT_HOTKEY_NONE: &str = "none";

pub const MAX_WALLPAPER_FILE_BYTES: u64 = 20 * 1024 * 1024;
const MAX_WALLPAPER_PATH_BYTES: usize = 2048;

/// Minimum interval after a FAILED Keychain auto-unlock attempt so an outdated
/// stored password can never trigger macOS login lockout. Successful unlocks clear
/// the failure cooldown immediately so rapid disconnect/reconnect keeps working.
pub const AUTO_UNLOCK_COOLDOWN: Duration = Duration::from_secs(15);

/// Window after `lock_screen_native()` during which `SACLockScreenImmediate` may
/// still be animating the Lock Screen fade-in / password field focus.
pub const LOCK_ON_CLOSE_SETTLE_WINDOW: Duration = Duration::from_millis(1200);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AutoUnlockOutcome {
    Unlocked,
    FailedWrongOrBlocked,
    CooldownActive,
    SkippedNotLocked,
    AbortedBeforeSubmit,
    AbortedAfterSubmit,
}

#[derive(Debug, Clone, Copy, Default)]
struct EpochAutoUnlockState {
    active_attempts: usize,
    latched: bool,
}

#[derive(Debug, Default)]
pub struct RemoteEnrollRateLimiter {
    consecutive_failures: u32,
    cooldown_until: Option<Instant>,
}

impl RemoteEnrollRateLimiter {
    pub fn check_allowed(&mut self, now: Instant) -> bool {
        if let Some(until) = self.cooldown_until {
            if now < until {
                return false;
            }
            self.cooldown_until = None;
            self.consecutive_failures = 0;
        }
        true
    }

    pub fn record_wrong_password(&mut self, now: Instant) {
        self.consecutive_failures = self.consecutive_failures.saturating_add(1);
        if self.consecutive_failures >= REMOTE_ENROLL_MAX_QUICK_FAILURES {
            self.cooldown_until = Some(now + REMOTE_ENROLL_COOLDOWN);
        }
    }

    pub fn record_success(&mut self) {
        self.consecutive_failures = 0;
        self.cooldown_until = None;
    }
}

/// Owned secret string that volatile-zeroizes its backing UTF-8 buffer on drop.
pub struct ZeroizingPassword(String);

impl ZeroizingPassword {
    pub fn new(s: String) -> Self {
        Self(s)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl Drop for ZeroizingPassword {
    fn drop(&mut self) {
        zeroize_string_bytes(&mut self.0);
    }
}

pub fn zeroize_string_bytes(s: &mut String) {
    // SAFETY: writing 0 bytes preserves valid UTF-8 (all NUL bytes are valid UTF-8).
    let bytes = unsafe { s.as_bytes_mut() };
    for b in bytes.iter_mut() {
        unsafe { std::ptr::write_volatile(b, 0) };
    }
    std::sync::atomic::compiler_fence(Ordering::SeqCst);
    s.clear();
}

/// Single-allocation NUL-terminated secret buffer that volatile-zeroizes on drop.
/// Avoids `[u8]::to_vec() + push(0)` reallocation that would leave an un-zeroized copy on the heap.
#[cfg(any(target_os = "macos", test))]
pub struct ZeroizingCBytes(Vec<u8>);

#[cfg(any(target_os = "macos", test))]
impl ZeroizingCBytes {
    pub fn from_str_nul(s: &str) -> Self {
        let mut buf = Vec::with_capacity(s.len().saturating_add(1));
        buf.extend_from_slice(s.as_bytes());
        buf.push(0);
        Self(buf)
    }

    #[cfg(target_os = "macos")]
    pub fn as_c_ptr(&self) -> *const std::os::raw::c_char {
        self.0.as_ptr() as *const std::os::raw::c_char
    }
}

#[cfg(any(target_os = "macos", test))]
impl Drop for ZeroizingCBytes {
    fn drop(&mut self) {
        for b in self.0.iter_mut() {
            unsafe { std::ptr::write_volatile(b, 0) };
        }
        std::sync::atomic::compiler_fence(Ordering::SeqCst);
        self.0.clear();
    }
}

static LAST_AUTO_UNLOCK_FAILURE: Mutex<Option<Instant>> = Mutex::new(None);
static REMOTE_ENROLL_VERIFY_LOCK: Mutex<()> = Mutex::new(());
static REMOTE_ENROLL_RATE_LIMITER: Mutex<RemoteEnrollRateLimiter> = Mutex::new(
    RemoteEnrollRateLimiter {
        consecutive_failures: 0,
        cooldown_until: None,
    },
);
#[cfg(target_os = "macos")]
static AUTO_UNLOCK_EXEC_LOCK: Mutex<()> = Mutex::new(());
static LAST_AUTO_UNLOCK_SUBMITTED_EPOCH: AtomicU64 = AtomicU64::new(0);
static LAST_LOCK_ON_CLOSE_AT: Mutex<Option<Instant>> = Mutex::new(None);
static AUTO_UNLOCKED_CONN_IDS: Mutex<Option<HashSet<i32>>> = Mutex::new(None);
static AUTO_UNLOCKED_EPOCHS: Mutex<Option<HashMap<u64, EpochAutoUnlockState>>> = Mutex::new(None);
#[cfg(target_os = "macos")]
static LAST_LOCAL_EXIT_EPOCH: AtomicU64 = AtomicU64::new(0);

#[cfg(target_os = "macos")]
static PRIVACY_PREFS_SYNC_LOCK: Mutex<()> = Mutex::new(());

#[cfg(target_os = "macos")]
static INSTALL_SCRAP_HOOK_ONCE: Once = Once::new();

#[cfg(target_os = "macos")]
extern "C" {
    fn MacWakeDisplay() -> bool;
    fn MacLockScreenImmediate() -> bool;
    fn MacIsScreenLocked() -> bool;
    fn MacGetPrivacyModeEpoch() -> u64;
    fn MacGetCurrentUsername(buf: *mut std::os::raw::c_char, buf_len: usize) -> bool;
    fn MacConfigurePrivacyPresentation(
        use_wallpaper: bool,
        preset_utf8: *const std::os::raw::c_char,
        wallpaper_path_utf8: *const std::os::raw::c_char,
        hotkey_label_utf8: *const std::os::raw::c_char,
    );
    fn MacSetPrivacyExitHotkey(key_code: i32, modifier_mask: u64, enabled: bool);
    fn MacFallbackPrivacyWallpaperToBlackout();
    fn MacEnsureBlackoutForLockScreen(expected_epoch: u64, schedule_upgrade_after_unlock: bool) -> bool;
    fn MacResumeWallpaperUpgradeIfUnlocked(expected_epoch: u64, delay_ms: u32);
    fn MacVerifyAutoUnlockPasswordOnly(password_utf8: *const std::os::raw::c_char) -> i32;
    fn MacVerifyAndStoreAutoUnlockPassword(password_utf8: *const std::os::raw::c_char) -> i32;
    fn MacClearAutoUnlockPassword() -> bool;
    fn MacHasAutoUnlockPassword() -> bool;
    fn MacPerformAutoUnlockFromKeychain(
        expected_epoch: u64,
        pre_key_delay_ms: u32,
        unlock_wait_budget_ms: u32,
    ) -> i32;
    fn MacPerformOneShotUnlockWithPassword(
        expected_epoch: u64,
        require_privacy_shield: bool,
        password_utf8: *const std::os::raw::c_char,
        pre_key_delay_ms: u32,
        unlock_wait_budget_ms: u32,
    ) -> i32;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PrivacyExitHotkeySpec {
    pub preset: &'static str,
    pub key_code: i32,
    pub modifier_mask: u64,
    pub enabled: bool,
    pub label: &'static str,
}

// macOS CGEventFlags masks
const CG_FLAG_CONTROL: u64 = 0x0004_0000;
const CG_FLAG_ALTERNATE: u64 = 0x0008_0000;
const CG_FLAG_COMMAND: u64 = 0x0010_0000;
// macOS virtual keycodes
const MAC_VK_ANSI_P: i32 = 0x23;
const MAC_VK_ANSI_X: i32 = 0x07;
const MAC_VK_ESCAPE: i32 = 0x35;

pub fn parse_exit_hotkey(raw: &str) -> PrivacyExitHotkeySpec {
    match raw.trim().to_ascii_lowercase().as_str() {
        "" | PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_P => PrivacyExitHotkeySpec {
            preset: PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_P,
            key_code: MAC_VK_ANSI_P,
            modifier_mask: CG_FLAG_CONTROL | CG_FLAG_ALTERNATE | CG_FLAG_COMMAND,
            enabled: true,
            label: "⌃⌥⌘P",
        },
        PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_ESC => PrivacyExitHotkeySpec {
            preset: PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_ESC,
            key_code: MAC_VK_ESCAPE,
            modifier_mask: CG_FLAG_CONTROL | CG_FLAG_ALTERNATE | CG_FLAG_COMMAND,
            enabled: true,
            label: "⌃⌥⌘Esc",
        },
        PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_X => PrivacyExitHotkeySpec {
            preset: PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_X,
            key_code: MAC_VK_ANSI_X,
            modifier_mask: CG_FLAG_CONTROL | CG_FLAG_ALTERNATE | CG_FLAG_COMMAND,
            enabled: true,
            label: "⌃⌥⌘X",
        },
        PRIVACY_EXIT_HOTKEY_NONE => PrivacyExitHotkeySpec {
            preset: PRIVACY_EXIT_HOTKEY_NONE,
            key_code: -1,
            modifier_mask: 0,
            enabled: false,
            label: "",
        },
        _ => PrivacyExitHotkeySpec {
            preset: PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_P,
            key_code: MAC_VK_ANSI_P,
            modifier_mask: CG_FLAG_CONTROL | CG_FLAG_ALTERNATE | CG_FLAG_COMMAND,
            enabled: true,
            label: "⌃⌥⌘P",
        },
    }
}

pub fn parse_privacy_guard_enabled(raw: &str) -> bool {
    !raw.trim().eq_ignore_ascii_case("N")
}

pub fn parse_privacy_display_uses_wallpaper(raw: &str) -> bool {
    !raw.trim().eq_ignore_ascii_case(PRIVACY_DISPLAY_MODE_BLACK)
}

pub fn resolve_effective_wallpaper_preset(
    raw_preset: &str,
    has_valid_custom_path: bool,
) -> &'static str {
    match raw_preset.trim().to_ascii_lowercase().as_str() {
        "" => {
            if has_valid_custom_path {
                PRIVACY_WALLPAPER_PRESET_CUSTOM
            } else {
                PRIVACY_WALLPAPER_PRESET_DEFAULT
            }
        }
        PRIVACY_WALLPAPER_PRESET_CUSTOM => {
            if has_valid_custom_path {
                PRIVACY_WALLPAPER_PRESET_CUSTOM
            } else {
                PRIVACY_WALLPAPER_PRESET_DEFAULT
            }
        }
        PRIVACY_WALLPAPER_PRESET_DEFAULT => PRIVACY_WALLPAPER_PRESET_DEFAULT,
        PRIVACY_WALLPAPER_PRESET_UPDATE => PRIVACY_WALLPAPER_PRESET_UPDATE,
        PRIVACY_WALLPAPER_PRESET_TERMINAL => PRIVACY_WALLPAPER_PRESET_TERMINAL,
        PRIVACY_WALLPAPER_PRESET_CAPY => PRIVACY_WALLPAPER_PRESET_CAPY,
        PRIVACY_WALLPAPER_PRESET_CLOCK => PRIVACY_WALLPAPER_PRESET_CLOCK,
        PRIVACY_WALLPAPER_PRESET_AURORA => PRIVACY_WALLPAPER_PRESET_AURORA,
        _ => PRIVACY_WALLPAPER_PRESET_DEFAULT,
    }
}

pub fn is_privacy_guard_config_option(key: &str) -> bool {
    matches!(
        key,
        OPTION_KAPI_PRIVACY_GUARD
            | OPTION_KAPI_PRIVACY_DISPLAY_MODE
            | OPTION_KAPI_PRIVACY_WALLPAPER_PRESET
            | OPTION_KAPI_PRIVACY_WALLPAPER_PATH
            | OPTION_KAPI_PRIVACY_EXIT_HOTKEY
            | OPTION_KAPI_PRIVACY_LOCK_ON_EXIT
            | OPTION_KAPI_AUTO_UNLOCK_ENABLED
    )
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

pub fn validate_wallpaper_path_value(value: &str, check_disk: bool) -> ResultType<()> {
    if value.is_empty() {
        return Ok(());
    }
    if value.len() > MAX_WALLPAPER_PATH_BYTES || value.as_bytes().contains(&0) {
        bail!("Invalid wallpaper path");
    }
    let path = Path::new(value);
    if !path.is_absolute() {
        bail!("Wallpaper path must be absolute");
    }
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    if !matches!(ext.as_str(), "png" | "jpg" | "jpeg" | "webp" | "heic") {
        bail!("Unsupported wallpaper image format: {}", ext);
    }
    if check_disk {
        let meta = std::fs::symlink_metadata(path)
            .map_err(|e| anyhow!("Wallpaper file is not readable: {}", e))?;
        if !meta.file_type().is_file() {
            bail!("Wallpaper path must be a regular file");
        }
        if meta.len() == 0 || meta.len() > MAX_WALLPAPER_FILE_BYTES {
            bail!("Wallpaper file size must be between 1B and 20MB");
        }
    }
    Ok(())
}

pub fn validate_privacy_guard_option_value(key: &str, value: &str) -> ResultType<()> {
    match key {
        OPTION_KAPI_PRIVACY_GUARD | OPTION_KAPI_PRIVACY_LOCK_ON_EXIT => {
            if value != "" && value != "Y" && value != "N" {
                bail!("Invalid value for {}: expected '', 'Y', or 'N'", key);
            }
            Ok(())
        }
        OPTION_KAPI_AUTO_UNLOCK_ENABLED => {
            if value != "" && value != "Y" {
                bail!("Invalid value for {}: expected '' or 'Y'", key);
            }
            Ok(())
        }
        OPTION_KAPI_PRIVACY_DISPLAY_MODE => {
            if value != ""
                && value != PRIVACY_DISPLAY_MODE_WALLPAPER
                && value != PRIVACY_DISPLAY_MODE_BLACK
            {
                bail!(
                    "Invalid value for {}: expected '', '{}', or '{}'",
                    key,
                    PRIVACY_DISPLAY_MODE_WALLPAPER,
                    PRIVACY_DISPLAY_MODE_BLACK
                );
            }
            Ok(())
        }
        OPTION_KAPI_PRIVACY_WALLPAPER_PRESET => {
            if !matches!(
                value,
                "" | PRIVACY_WALLPAPER_PRESET_DEFAULT
                    | PRIVACY_WALLPAPER_PRESET_UPDATE
                    | PRIVACY_WALLPAPER_PRESET_TERMINAL
                    | PRIVACY_WALLPAPER_PRESET_CAPY
                    | PRIVACY_WALLPAPER_PRESET_CLOCK
                    | PRIVACY_WALLPAPER_PRESET_AURORA
                    | PRIVACY_WALLPAPER_PRESET_CUSTOM
            ) {
                bail!("Invalid wallpaper preset: {}", value);
            }
            Ok(())
        }
        OPTION_KAPI_PRIVACY_WALLPAPER_PATH => validate_wallpaper_path_value(value, true),
        OPTION_KAPI_PRIVACY_EXIT_HOTKEY => {
            if !matches!(
                value,
                "" | PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_P
                    | PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_ESC
                    | PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_X
                    | PRIVACY_EXIT_HOTKEY_NONE
            ) {
                bail!("Invalid exit hotkey preset: {}", value);
            }
            Ok(())
        }
        _ => bail!("Unknown privacy guard option: {}", key),
    }
}

pub fn is_privacy_guard_enabled() -> bool {
    parse_privacy_guard_enabled(&Config::get_option(OPTION_KAPI_PRIVACY_GUARD))
}

pub fn parse_privacy_lock_on_exit_enabled(raw: &str) -> bool {
    raw.trim().eq_ignore_ascii_case("Y")
}

pub fn is_privacy_lock_on_exit_enabled() -> bool {
    parse_privacy_lock_on_exit_enabled(&Config::get_option(OPTION_KAPI_PRIVACY_LOCK_ON_EXIT))
}

pub fn is_privacy_wallpaper_mode_enabled() -> bool {
    parse_privacy_display_uses_wallpaper(&Config::get_option(OPTION_KAPI_PRIVACY_DISPLAY_MODE))
}

pub fn current_privacy_wallpaper_preset() -> String {
    Config::get_option(OPTION_KAPI_PRIVACY_WALLPAPER_PRESET)
}

pub fn current_privacy_wallpaper_path() -> String {
    Config::get_option(OPTION_KAPI_PRIVACY_WALLPAPER_PATH)
}

pub fn current_privacy_exit_hotkey() -> PrivacyExitHotkeySpec {
    parse_exit_hotkey(&Config::get_option(OPTION_KAPI_PRIVACY_EXIT_HOTKEY))
}

pub fn is_auto_unlock_enabled() -> bool {
    is_privacy_guard_enabled() && Config::get_option(OPTION_KAPI_AUTO_UNLOCK_ENABLED) == "Y"
}

/// Decides whether the remote controller is allowed to disable host-enforced Privacy Guard
/// via the "解除防窥" function key.
/// - Same-account `owner` ticket (`Some("owner")`) and direct password sessions (`None`): ALLOWED.
/// - Shared colleague ticket (`Some("shared")`): DENIED (colleague cannot lower owner's shield).
pub fn can_client_disable_privacy_guard(
    privacy_guard_active: bool,
    ticket_scope: Option<&str>,
) -> bool {
    if !privacy_guard_active {
        return true;
    }
    ticket_scope != Some("shared")
}

/// Decides whether `Connection::on_close` must lock the host screen.
/// Locks ONLY when host-side `privacy_lock_on_exit` is enabled AND
/// (`privacy_guard_active` is active at disconnect OR `auto_unlocked_session` is true).
/// Legacy controller-side `lock_after_session_end` is intentionally ignored so
/// host policy is the single source of truth (explicit one-shot `Insert Lock`
/// via `Misc::LockScreen` remains unaffected).
/// Never locks if unauthorized or seamlessly taken over by a same-session reconnect.
pub fn should_lock_on_close(
    authorized: bool,
    reconnected: bool,
    _lock_arg: bool,
    _lock_after_session_end: bool,
    _keyboard_enabled: bool,
    privacy_guard_active: bool,
    auto_unlocked_session: bool,
    privacy_lock_on_exit: bool,
) -> bool {
    if !authorized || reconnected {
        return false;
    }
    (privacy_guard_active || auto_unlocked_session) && privacy_lock_on_exit
}

/// Pure policy gate deciding whether an incoming desktop session may trigger
/// Keychain-backed macOS lock-screen auto-unlock.
///
/// Every single security invariant must hold simultaneously:
/// 1. Privacy Guard is enabled on host
/// 2. Auto-unlock is explicitly opted-in on host
/// 3. Session authenticated via same-account `owner` Ed25519 connect ticket
///    (NEVER shared user, password-only, or click-approve)
/// 4. Physical screen shield (Privacy Mode) is ALREADY active for this session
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
    last_failure: &mut Option<Instant>,
    now: Instant,
    cooldown: Duration,
) -> bool {
    if let Some(prev) = *last_failure {
        if now.saturating_duration_since(prev) < cooldown {
            return false;
        }
    }
    true
}

pub fn record_auto_unlock_failure_state(
    last_failure: &mut Option<Instant>,
    now: Instant,
    outcome: AutoUnlockOutcome,
) {
    match outcome {
        AutoUnlockOutcome::Unlocked | AutoUnlockOutcome::SkippedNotLocked => {
            *last_failure = None;
        }
        AutoUnlockOutcome::FailedWrongOrBlocked => {
            *last_failure = Some(now);
        }
        AutoUnlockOutcome::CooldownActive
        | AutoUnlockOutcome::AbortedBeforeSubmit
        | AutoUnlockOutcome::AbortedAfterSubmit => {}
    }
}

pub fn epoch_has_submitted_auto_unlock(epoch: u64) -> bool {
    epoch != 0 && LAST_AUTO_UNLOCK_SUBMITTED_EPOCH.load(Ordering::Acquire) == epoch
}

/// Computes pre-keystroke delay (ms) for macOS Lock Screen password injection:
/// normally 220ms after display wake; padded up to 600ms when `SACLockScreenImmediate`
/// ran within the last 1.2s so the Lock Screen fade-in & text field focus finish first.
pub fn compute_auto_unlock_pre_key_delay_ms(recent_lock_elapsed: Option<Duration>) -> u32 {
    const BASE_DELAY_MS: u32 = 220;
    const TARGET_POST_LOCK_MS: u32 = 700;
    const MAX_DELAY_MS: u32 = 600;
    match recent_lock_elapsed {
        Some(elapsed) if elapsed < LOCK_ON_CLOSE_SETTLE_WINDOW => {
            let elapsed_ms = elapsed.as_millis().min(u32::MAX as u128) as u32;
            let needed = TARGET_POST_LOCK_MS.saturating_sub(elapsed_ms);
            needed.clamp(BASE_DELAY_MS, MAX_DELAY_MS)
        }
        _ => BASE_DELAY_MS,
    }
}

pub fn recent_lock_on_close_elapsed() -> Option<Duration> {
    let guard = LAST_LOCK_ON_CLOSE_AT
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    let ts = (*guard)?;
    let elapsed = ts.elapsed();
    if elapsed < Duration::from_secs(3) {
        Some(elapsed)
    } else {
        None
    }
}

pub fn record_lock_on_close_now() {
    let mut guard = LAST_LOCK_ON_CLOSE_AT
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    *guard = Some(Instant::now());
}

pub fn clear_recent_lock_on_close_before(before: Instant) {
    let mut guard = LAST_LOCK_ON_CLOSE_AT
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    if guard.map_or(false, |ts| ts <= before) {
        *guard = None;
    }
}

#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn KapiIsWithinLockOnCloseSettleWindow() -> bool {
    recent_lock_on_close_elapsed().map_or(false, |e| e < LOCK_ON_CLOSE_SETTLE_WINDOW)
}

#[cfg(target_os = "macos")]
pub fn run_serialized_with_auto_unlock<F, R>(f: F) -> R
where
    F: FnOnce() -> R,
{
    let _guard = AUTO_UNLOCK_EXEC_LOCK
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    f()
}

pub fn reset_auto_unlock_failure_cooldown() {
    let mut guard = LAST_AUTO_UNLOCK_FAILURE
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    *guard = None;
}

pub fn mark_session_auto_unlocked(conn_id: i32) {
    let mut guard = AUTO_UNLOCKED_CONN_IDS
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    guard.get_or_insert_with(HashSet::new).insert(conn_id);
}

pub fn is_session_auto_unlocked(conn_id: i32) -> bool {
    let guard = AUTO_UNLOCKED_CONN_IDS
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    guard.as_ref().map_or(false, |s| s.contains(&conn_id))
}

pub fn clear_session_auto_unlocked(conn_id: i32) {
    let mut guard = AUTO_UNLOCKED_CONN_IDS
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    if let Some(set) = guard.as_mut() {
        set.remove(&conn_id);
    }
}

/// Atomically transfers/propagates `old_conn_id`'s auto-unlocked mark to `new_conn_id`
/// under a single `AUTO_UNLOCKED_CONN_IDS` lock acquisition (pure leaf lock).
pub fn propagate_session_auto_unlocked(old_conn_id: i32, new_conn_id: i32, force_mark: bool) {
    let mut guard = AUTO_UNLOCKED_CONN_IDS
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    let set = guard.get_or_insert_with(HashSet::new);
    let was_marked = set.remove(&old_conn_id);
    if force_mark || was_marked {
        set.insert(new_conn_id);
    }
}

/// Non-destructively copies `from_conn_id`'s auto-unlocked mark to `to_conn_id` (used when
/// a co-connecting device shares an active Privacy Mode shield without displacing the owner).
pub fn copy_session_auto_unlocked(from_conn_id: i32, to_conn_id: i32) -> bool {
    let mut guard = AUTO_UNLOCKED_CONN_IDS
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    let set = guard.get_or_insert_with(HashSet::new);
    if set.contains(&from_conn_id) {
        set.insert(to_conn_id);
        true
    } else {
        false
    }
}

pub fn begin_epoch_auto_unlock(epoch: u64) {
    if epoch == 0 {
        return;
    }
    let mut guard = AUTO_UNLOCKED_EPOCHS
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    let map = guard.get_or_insert_with(HashMap::new);
    map.entry(epoch).or_default().active_attempts += 1;
    // Keep strictly bounded while preserving active and recent monotonic privacy epochs.
    let min_keep = epoch.saturating_sub(4);
    map.retain(|&e, st| e >= min_keep || st.active_attempts > 0);
}

pub fn commit_epoch_auto_unlock(epoch: u64) {
    if epoch == 0 {
        return;
    }
    let mut guard = AUTO_UNLOCKED_EPOCHS
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    let map = guard.get_or_insert_with(HashMap::new);
    let st = map.entry(epoch).or_default();
    st.latched = true;
    st.active_attempts = st.active_attempts.saturating_sub(1);
    let min_keep = epoch.saturating_sub(4);
    map.retain(|&e, s| e >= min_keep || s.active_attempts > 0);
}

pub fn abort_epoch_auto_unlock(epoch: u64) {
    if epoch == 0 {
        return;
    }
    let mut guard = AUTO_UNLOCKED_EPOCHS
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    if let Some(map) = guard.as_mut() {
        if let Some(st) = map.get_mut(&epoch) {
            st.active_attempts = st.active_attempts.saturating_sub(1);
            if !st.latched && st.active_attempts == 0 {
                map.remove(&epoch);
            }
        }
    }
}

pub fn is_epoch_auto_unlocked(epoch: u64) -> bool {
    if epoch == 0 {
        return false;
    }
    let guard = AUTO_UNLOCKED_EPOCHS
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    guard
        .as_ref()
        .and_then(|m| m.get(&epoch))
        .map_or(false, |st| st.latched || st.active_attempts > 0)
}

pub fn sync_macos_privacy_preferences() {
    #[cfg(target_os = "macos")]
    {
        // Serialize Config reads + native presentation updates across concurrent
        // spawn_blocking IPC writes and turn_on_privacy calls so an older snapshot
        // can never overtake a newer write and claim a higher mySeq.
        let _sync_guard = PRIVACY_PREFS_SYNC_LOCK
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let use_wallpaper = is_privacy_wallpaper_mode_enabled();
        let raw_preset = current_privacy_wallpaper_preset();
        let wants_custom = raw_preset.trim().is_empty()
            || raw_preset
                .trim()
                .eq_ignore_ascii_case(PRIVACY_WALLPAPER_PRESET_CUSTOM);
        let safe_path = if use_wallpaper && wants_custom {
            let raw_path = current_privacy_wallpaper_path();
            if validate_wallpaper_path_value(&raw_path, true).is_ok() {
                raw_path
            } else {
                String::new()
            }
        } else {
            String::new()
        };
        let effective_preset =
            resolve_effective_wallpaper_preset(&raw_preset, !safe_path.is_empty());
        let hotkey = current_privacy_exit_hotkey();
        let c_preset = std::ffi::CString::new(effective_preset).unwrap_or_default();
        let c_path = std::ffi::CString::new(safe_path).unwrap_or_default();
        let c_label = std::ffi::CString::new(hotkey.label).unwrap_or_default();
        unsafe {
            MacSetPrivacyExitHotkey(hotkey.key_code, hotkey.modifier_mask, hotkey.enabled);
            MacConfigurePrivacyPresentation(
                use_wallpaper,
                c_preset.as_ptr(),
                c_path.as_ptr(),
                c_label.as_ptr(),
            );
        }
    }
}

#[cfg(target_os = "macos")]
fn on_scrap_cg_fallback() {
    unsafe {
        MacFallbackPrivacyWallpaperToBlackout();
    }
}

pub fn install_scrap_cg_fallback_hook() {
    #[cfg(target_os = "macos")]
    {
        INSTALL_SCRAP_HOOK_ONCE.call_once(|| {
            scrap::quartz::set_cg_fallback_hook(on_scrap_cg_fallback);
        });
    }
}

#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn KapiScrapIsSckOsSupported() -> bool {
    scrap::quartz::is_sck_supported()
}

#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn KapiScrapIsSckSupported() -> bool {
    scrap::quartz::is_sck_supported() && !scrap::quartz::has_active_cg_capturers()
}

#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn KapiScrapRequestCgUpgradeToSck() {
    scrap::quartz::request_cg_capturers_upgrade_to_sck();
}

#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn KapiScrapSetExcludedWindowIDs(window_ids: *const u32, count: u32) -> bool {
    if window_ids.is_null() || count == 0 {
        return scrap::quartz::set_excluded_window_ids(&[]);
    }
    let slice = unsafe { std::slice::from_raw_parts(window_ids, count as usize) };
    scrap::quartz::set_excluded_window_ids(slice)
}

#[cfg(target_os = "macos")]
fn exit_macos_privacy_mode_safely(
    epoch: u64,
    reason: &str,
    notify_state: crate::privacy_mode::PrivacyModeState,
) -> bool {
    if epoch == 0 || current_privacy_mode_epoch() != epoch {
        return false;
    }
    let prev = LAST_LOCAL_EXIT_EPOCH.swap(epoch, Ordering::AcqRel);
    if prev == epoch {
        return false;
    }
    // Serialize with any in-flight Keychain auto-unlock (lock order: AUTO_UNLOCK_EXEC_LOCK ->
    // PRIVACY_MODE -> main queue -> g_privacyModeMutex, always invoked from GCD global queue)
    // so a submitted `kVK_Return` cannot finish authenticating AFTER the shield is torn down.
    let _auto_unlock_guard = AUTO_UNLOCK_EXEC_LOCK
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    if current_privacy_mode_epoch() != epoch {
        return false;
    }
    log::info!(
        "macOS host privacy exit triggered ({}, epoch={})",
        reason,
        epoch
    );
    let Some(initial_conn_id) = crate::privacy_mode::get_privacy_mode_conn_id() else {
        let _ = LAST_LOCAL_EXIT_EPOCH.compare_exchange(
            epoch,
            0,
            Ordering::AcqRel,
            Ordering::Acquire,
        );
        return false;
    };
    if initial_conn_id == crate::privacy_mode::INVALID_PRIVACY_MODE_CONN_ID {
        let _ = LAST_LOCAL_EXIT_EPOCH.compare_exchange(
            epoch,
            0,
            Ordering::AcqRel,
            Ordering::Acquire,
        );
        return false;
    }
    // Security invariant (fail closed): if this privacy epoch or connection auto-unlocked the Mac
    // from Lock Screen, exiting privacy mode (whether via local hotkey or native error shutdown)
    // MUST confirm the screen is locked BEFORE lifting the shield so bystanders never gain
    // unlocked desktop access, regardless of concurrent same-session conn_id handovers.
    let any_participant_auto_unlocked = is_session_auto_unlocked(initial_conn_id)
        || crate::privacy_mode::active_privacy_participant_conn_ids()
            .into_iter()
            .any(is_session_auto_unlocked);
    if is_epoch_auto_unlocked(epoch)
        || epoch_has_submitted_auto_unlock(epoch)
        || any_participant_auto_unlocked
    {
        if !lock_screen_native() {
            log::error!(
                "macOS privacy exit ({}) refused to lift shield: SACLockScreenImmediate failed for auto-unlocked session (conn_id={}, epoch={})",
                reason,
                initial_conn_id,
                epoch
            );
            let _ = LAST_LOCAL_EXIT_EPOCH.compare_exchange(
                epoch,
                0,
                Ordering::AcqRel,
                Ordering::Acquire,
            );
            return true;
        }
        let mut locked_confirmed = false;
        for _ in 0..50 {
            if current_privacy_mode_epoch() != epoch {
                return false;
            }
            if is_screen_locked_fast() {
                locked_confirmed = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        if !locked_confirmed {
            log::error!(
                "macOS privacy exit ({}) refused to lift shield: screen lock not confirmed within 2.5s for auto-unlocked session (conn_id={}, epoch={})",
                reason,
                initial_conn_id,
                epoch
            );
            let _ = LAST_LOCAL_EXIT_EPOCH.compare_exchange(
                epoch,
                0,
                Ordering::AcqRel,
                Ordering::Acquire,
            );
            return true;
        }
    }
    if current_privacy_mode_epoch() != epoch {
        return false;
    }
    // Re-fetch active privacy owner after lock confirmation in case a same-session reconnect
    // transferred ownership (old_conn_id -> new_conn_id) on the same epoch during the wait.
    let Some(current_conn_id) = crate::privacy_mode::get_privacy_mode_conn_id()
        .filter(|&id| id != crate::privacy_mode::INVALID_PRIVACY_MODE_CONN_ID)
    else {
        let _ = LAST_LOCAL_EXIT_EPOCH.compare_exchange(
            epoch,
            0,
            Ordering::AcqRel,
            Ordering::Acquire,
        );
        return false;
    };
    let any_current_participant_auto_unlocked = is_session_auto_unlocked(current_conn_id)
        || crate::privacy_mode::active_privacy_participant_conn_ids()
            .into_iter()
            .any(is_session_auto_unlocked);
    if (is_epoch_auto_unlocked(epoch)
        || epoch_has_submitted_auto_unlock(epoch)
        || any_current_participant_auto_unlocked)
        && !is_screen_locked_fast()
    {
        log::error!(
            "macOS privacy exit ({}) refused to lift shield: current owner conn_id={} is auto-unlocked and screen is not locked",
            reason,
            current_conn_id
        );
        let _ = LAST_LOCAL_EXIT_EPOCH.compare_exchange(
            epoch,
            0,
            Ordering::AcqRel,
            Ordering::Acquire,
        );
        return true;
    }
    let impl_key = crate::privacy_mode::get_cur_impl_key().unwrap_or_default();
    let participant_ids = crate::privacy_mode::active_privacy_participant_conn_ids();
    if let Some(Err(e)) = crate::privacy_mode::turn_off_privacy(current_conn_id, None) {
        log::error!("Failed to exit privacy mode ({}): {}", reason, e);
        let _ = LAST_LOCAL_EXIT_EPOCH.compare_exchange(
            epoch,
            0,
            Ordering::AcqRel,
            Ordering::Acquire,
        );
        return true;
    }
    drop(_auto_unlock_guard);
    if participant_ids.is_empty() {
        crate::server::notify_privacy_mode_exited_locally(current_conn_id, impl_key, notify_state);
    } else {
        for pid in participant_ids {
            crate::server::notify_privacy_mode_exited_locally(
                pid,
                impl_key.clone(),
                notify_state.clone(),
            );
        }
    }
    true
}

#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn KapiOnLocalPrivacyExitHotkey(epoch: u64) {
    let _ = exit_macos_privacy_mode_safely(
        epoch,
        "local hotkey",
        crate::privacy_mode::PrivacyModeState::OffByPeer,
    );
}

#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn KapiOnLocalPrivacyExitAndDisconnect(epoch: u64) {
    if !exit_macos_privacy_mode_safely(
        epoch,
        "local exit and disconnect",
        crate::privacy_mode::PrivacyModeState::OffByPeer,
    ) {
        log::info!(
            "Skipped local privacy exit+disconnect for stale/inactive epoch={}",
            epoch
        );
        return;
    }
    let disconnected = crate::privacy_mode::close_remote_connections_by_host_command(true, &[]);
    log::info!(
        "Local privacy exit+disconnect completed (epoch={}, disconnected_remotes={})",
        epoch,
        disconnected
    );
}

#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn KapiOnNativePrivacyModeErrorShutdown(epoch: u64) {
    let _ = exit_macos_privacy_mode_safely(
        epoch,
        "native error shutdown",
        crate::privacy_mode::PrivacyModeState::OffUnknown,
    );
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
        let ok = unsafe { MacLockScreenImmediate() };
        if ok {
            let mut guard = LAST_LOCK_ON_CLOSE_AT
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            *guard = Some(Instant::now());
        }
        ok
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

pub fn ensure_blackout_for_lock_screen(
    expected_epoch: u64,
    schedule_upgrade_after_unlock: bool,
) -> bool {
    #[cfg(target_os = "macos")]
    {
        if expected_epoch == 0 {
            return false;
        }
        unsafe { MacEnsureBlackoutForLockScreen(expected_epoch, schedule_upgrade_after_unlock) }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (expected_epoch, schedule_upgrade_after_unlock);
        false
    }
}

pub fn resume_wallpaper_upgrade_if_unlocked(expected_epoch: u64, delay_ms: u32) {
    #[cfg(target_os = "macos")]
    {
        if expected_epoch != 0 {
            unsafe { MacResumeWallpaperUpgradeIfUnlocked(expected_epoch, delay_ms) }
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (expected_epoch, delay_ms);
    }
}

pub fn is_remote_auto_unlock_supported_platform() -> bool {
    cfg!(target_os = "macos")
}

pub fn current_console_username() -> String {
    #[cfg(target_os = "macos")]
    {
        let mut buf = [0u8; 256];
        let ok = unsafe {
            MacGetCurrentUsername(buf.as_mut_ptr() as *mut std::os::raw::c_char, buf.len())
        };
        if !ok {
            return String::new();
        }
        let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        String::from_utf8_lossy(&buf[..end]).trim().to_owned()
    }
    #[cfg(not(target_os = "macos"))]
    {
        String::new()
    }
}

/// Pure security gate for remote lock-screen unlock / Keychain auto-unlock enrollment.
/// Strictly requires:
/// 1. Supported host platform (macOS)
/// 2. E2E-encrypted transport (`is_secured == true`)
/// 3. Authenticated remote desktop session
/// 4. Same-account `owner` Ed25519 connect ticket (NEVER shared / password-only / click-approve)
/// 5. Host keyboard control enabled
/// 6. Host is NOT at FileVault / prelogin boot screen
pub fn evaluate_remote_auto_unlock_access(
    supported_platform: bool,
    is_secured: bool,
    is_authed_remote: bool,
    ticket_scope: Option<&str>,
    keyboard_enabled: bool,
    is_prelogin: bool,
) -> Result<(), &'static str> {
    if !supported_platform {
        return Err(ERR_REMOTE_UNLOCK_UNSUPPORTED_PLATFORM);
    }
    if !is_secured {
        return Err(ERR_REMOTE_UNLOCK_INSECURE_SESSION);
    }
    if !is_authed_remote || ticket_scope != Some("owner") || !keyboard_enabled {
        return Err(ERR_REMOTE_UNLOCK_UNAUTHORIZED_SCOPE);
    }
    if is_prelogin {
        return Err(ERR_REMOTE_UNLOCK_PRELOGIN_UNSUPPORTED);
    }
    Ok(())
}

pub fn validate_remote_auto_unlock_username(
    requested: &str,
    host_username: &str,
) -> Result<(), &'static str> {
    let host_trimmed = host_username.trim();
    if host_trimmed.is_empty() {
        return Err(ERR_REMOTE_UNLOCK_OD_VERIFY_FAILED);
    }
    let req_trimmed = requested.trim();
    if req_trimmed.is_empty() || req_trimmed != host_trimmed {
        return Err(ERR_REMOTE_UNLOCK_USERNAME_MISMATCH);
    }
    Ok(())
}

pub fn validate_remote_auto_unlock_password(password: &str) -> Result<(), &'static str> {
    if password.is_empty() {
        return Err(ERR_REMOTE_UNLOCK_EMPTY_PASSWORD);
    }
    if password.len() > MAX_REMOTE_AUTO_UNLOCK_PASSWORD_BYTES || password.as_bytes().contains(&0) {
        return Err(ERR_REMOTE_UNLOCK_INVALID_PASSWORD);
    }
    Ok(())
}

pub fn sanitize_remote_auto_unlock_request_id(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.len() <= MAX_REMOTE_AUTO_UNLOCK_REQUEST_ID_BYTES {
        return trimmed.to_owned();
    }
    let mut end = MAX_REMOTE_AUTO_UNLOCK_REQUEST_ID_BYTES;
    while end > 0 && !trimmed.is_char_boundary(end) {
        end -= 1;
    }
    trimmed[..end].to_owned()
}

pub fn compute_remote_auto_unlock_prompt(
    supported: bool,
    screen_locked: bool,
    is_prelogin: bool,
    auto_unlock_configured: bool,
    saved_password_failed: bool,
) -> (bool, &'static str) {
    if !supported || !screen_locked || is_prelogin {
        return (false, "");
    }
    if saved_password_failed {
        return (true, KAPI_REMOTE_AUTO_UNLOCK_PROMPT_SAVED_PASSWORD_FAILED);
    }
    if !auto_unlock_configured {
        return (true, KAPI_REMOTE_AUTO_UNLOCK_PROMPT_NOT_CONFIGURED);
    }
    (false, "")
}

pub fn check_remote_enroll_rate_limit() -> Result<(), &'static str> {
    let mut guard = REMOTE_ENROLL_RATE_LIMITER
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    if guard.check_allowed(Instant::now()) {
        Ok(())
    } else {
        Err(ERR_REMOTE_UNLOCK_COOLDOWN_ACTIVE)
    }
}

pub fn record_remote_enroll_wrong_password() {
    let mut guard = REMOTE_ENROLL_RATE_LIMITER
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    guard.record_wrong_password(Instant::now());
}

pub fn record_remote_enroll_success() {
    let mut guard = REMOTE_ENROLL_RATE_LIMITER
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    guard.record_success();
}

/// Atomically serializes remote OpenDirectory password verification against
/// `REMOTE_ENROLL_RATE_LIMITER` so concurrent connections cannot bypass the
/// brute-force threshold via TOCTOU. Returns `(had_password_before, result)`.
pub fn verify_remote_auto_unlock_credential_rate_limited(
    password: &str,
    save_to_host: bool,
) -> (bool, Result<(), &'static str>) {
    let _verify_guard = REMOTE_ENROLL_VERIFY_LOCK
        .lock()
        .unwrap_or_else(|p| p.into_inner());
    let had_password_before = has_auto_unlock_password();
    if let Err(code) = check_remote_enroll_rate_limit() {
        return (had_password_before, Err(code));
    }
    let res = if save_to_host {
        verify_and_store_auto_unlock_password_code(password)
    } else {
        verify_auto_unlock_password_only(password)
    };
    match res {
        Ok(()) => {
            record_remote_enroll_success();
            (had_password_before, Ok(()))
        }
        Err(code) => {
            if code == ERR_REMOTE_UNLOCK_WRONG_PASSWORD {
                record_remote_enroll_wrong_password();
            }
            (had_password_before, Err(code))
        }
    }
}

pub fn verify_auto_unlock_password_only(password: &str) -> Result<(), &'static str> {
    validate_remote_auto_unlock_password(password)?;
    #[cfg(target_os = "macos")]
    {
        let c_pwd = ZeroizingCBytes::from_str_nul(password);
        let rc = unsafe { MacVerifyAutoUnlockPasswordOnly(c_pwd.as_c_ptr()) };
        drop(c_pwd);
        match rc {
            0 => Ok(()),
            1 => Err(ERR_REMOTE_UNLOCK_INVALID_PASSWORD),
            2 => Err(ERR_REMOTE_UNLOCK_WRONG_PASSWORD),
            _ => Err(ERR_REMOTE_UNLOCK_OD_VERIFY_FAILED),
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = password;
        Err(ERR_REMOTE_UNLOCK_UNSUPPORTED_PLATFORM)
    }
}

pub fn verify_and_store_auto_unlock_password_code(password: &str) -> Result<(), &'static str> {
    validate_remote_auto_unlock_password(password)?;
    #[cfg(target_os = "macos")]
    {
        let c_pwd = ZeroizingCBytes::from_str_nul(password);
        let rc = unsafe { MacVerifyAndStoreAutoUnlockPassword(c_pwd.as_c_ptr()) };
        drop(c_pwd);
        match rc {
            0 => {
                reset_auto_unlock_failure_cooldown();
                Ok(())
            }
            1 => Err(ERR_REMOTE_UNLOCK_INVALID_PASSWORD),
            2 => Err(ERR_REMOTE_UNLOCK_WRONG_PASSWORD),
            3 => Err(ERR_REMOTE_UNLOCK_KEYCHAIN_STORE_FAILED),
            _ => Err(ERR_REMOTE_UNLOCK_OD_VERIFY_FAILED),
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = password;
        Err(ERR_REMOTE_UNLOCK_UNSUPPORTED_PLATFORM)
    }
}

/// Persists host-side Privacy Guard + Lock-Screen Auto-Unlock toggles directly inside
/// the host daemon (`--server`) after Keychain storage succeeds, verifying the effective
/// config actually took hold (rejects policy-pinned overrides cleanly).
pub fn persist_remote_auto_unlock_host_config() -> ResultType<()> {
    if !is_privacy_guard_enabled() {
        Config::set_option(OPTION_KAPI_PRIVACY_GUARD.to_owned(), "Y".to_owned());
    }
    Config::set_option(OPTION_KAPI_AUTO_UNLOCK_ENABLED.to_owned(), "Y".to_owned());
    if !is_privacy_guard_enabled() || !is_auto_unlock_enabled() {
        bail!("Host policy prevented enabling Privacy Guard or lock-screen auto-unlock");
    }
    sync_macos_privacy_preferences();
    Ok(())
}

pub fn perform_one_shot_unlock_with_password(
    expected_epoch: u64,
    require_privacy_shield: bool,
    password: &str,
    pre_key_delay_ms: u32,
) -> AutoUnlockOutcome {
    if validate_remote_auto_unlock_password(password).is_err() {
        return AutoUnlockOutcome::AbortedBeforeSubmit;
    }
    #[cfg(target_os = "macos")]
    {
        if require_privacy_shield && expected_epoch == 0 {
            return AutoUnlockOutcome::AbortedBeforeSubmit;
        }
        let _exec_guard = AUTO_UNLOCK_EXEC_LOCK
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        if !is_screen_locked_fast() {
            if require_privacy_shield && epoch_has_submitted_auto_unlock(expected_epoch) {
                return AutoUnlockOutcome::Unlocked;
            }
            return AutoUnlockOutcome::SkippedNotLocked;
        }
        let c_pwd = ZeroizingCBytes::from_str_nul(password);
        let attempt_started = Instant::now();
        let rc = unsafe {
            MacPerformOneShotUnlockWithPassword(
                expected_epoch,
                require_privacy_shield,
                c_pwd.as_c_ptr(),
                pre_key_delay_ms,
                2200,
            )
        };
        drop(c_pwd);
        let outcome = match rc {
            1 => {
                if require_privacy_shield && expected_epoch != 0 {
                    LAST_AUTO_UNLOCK_SUBMITTED_EPOCH.store(expected_epoch, Ordering::Release);
                }
                AutoUnlockOutcome::Unlocked
            }
            0 => {
                if require_privacy_shield && expected_epoch != 0 {
                    LAST_AUTO_UNLOCK_SUBMITTED_EPOCH.store(expected_epoch, Ordering::Release);
                }
                AutoUnlockOutcome::FailedWrongOrBlocked
            }
            -2 => {
                if require_privacy_shield && expected_epoch != 0 {
                    LAST_AUTO_UNLOCK_SUBMITTED_EPOCH.store(expected_epoch, Ordering::Release);
                }
                AutoUnlockOutcome::AbortedAfterSubmit
            }
            2 => {
                if require_privacy_shield && epoch_has_submitted_auto_unlock(expected_epoch) {
                    AutoUnlockOutcome::Unlocked
                } else {
                    AutoUnlockOutcome::SkippedNotLocked
                }
            }
            _ => AutoUnlockOutcome::AbortedBeforeSubmit,
        };
        if outcome == AutoUnlockOutcome::Unlocked {
            clear_recent_lock_on_close_before(attempt_started);
        }
        outcome
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (expected_epoch, require_privacy_shield, pre_key_delay_ms);
        AutoUnlockOutcome::AbortedBeforeSubmit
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
        let c_pwd = ZeroizingCBytes::from_str_nul(password);
        let rc = unsafe { MacVerifyAndStoreAutoUnlockPassword(c_pwd.as_c_ptr()) };
        drop(c_pwd);
        match rc {
            0 => {
                reset_auto_unlock_failure_cooldown();
                Ok(())
            }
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

pub fn perform_auto_unlock_from_keychain(
    expected_epoch: u64,
    pre_key_delay_ms: u32,
) -> AutoUnlockOutcome {
    #[cfg(target_os = "macos")]
    {
        if expected_epoch == 0 {
            return AutoUnlockOutcome::AbortedBeforeSubmit;
        }
        // Serialize concurrent callers (e.g., same-session mobile reconnect arriving mid-unlock)
        // so the newer connection waits for typing + unlock settlement instead of starting video
        // capture on Lock Screen password dots or prematurely clearing `AUTO_UNLOCKED_CONN_IDS`.
        let _exec_guard = AUTO_UNLOCK_EXEC_LOCK
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        if !is_screen_locked_fast() {
            reset_auto_unlock_failure_cooldown();
            if epoch_has_submitted_auto_unlock(expected_epoch) {
                return AutoUnlockOutcome::Unlocked;
            }
            return AutoUnlockOutcome::SkippedNotLocked;
        }
        {
            let mut guard = LAST_AUTO_UNLOCK_FAILURE
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            if !try_claim_auto_unlock_slot(&mut guard, Instant::now(), AUTO_UNLOCK_COOLDOWN) {
                log::warn!("Skipping auto-unlock: failure cooldown active");
                return AutoUnlockOutcome::CooldownActive;
            }
        }
        let attempt_started = Instant::now();
        let rc = unsafe {
            MacPerformAutoUnlockFromKeychain(expected_epoch, pre_key_delay_ms, 2200)
        };
        let outcome = match rc {
            1 => {
                LAST_AUTO_UNLOCK_SUBMITTED_EPOCH.store(expected_epoch, Ordering::Release);
                AutoUnlockOutcome::Unlocked
            }
            0 => {
                LAST_AUTO_UNLOCK_SUBMITTED_EPOCH.store(expected_epoch, Ordering::Release);
                AutoUnlockOutcome::FailedWrongOrBlocked
            }
            -2 => {
                LAST_AUTO_UNLOCK_SUBMITTED_EPOCH.store(expected_epoch, Ordering::Release);
                AutoUnlockOutcome::AbortedAfterSubmit
            }
            2 => {
                if epoch_has_submitted_auto_unlock(expected_epoch) {
                    AutoUnlockOutcome::Unlocked
                } else {
                    AutoUnlockOutcome::SkippedNotLocked
                }
            }
            _ => AutoUnlockOutcome::AbortedBeforeSubmit,
        };
        {
            let mut guard = LAST_AUTO_UNLOCK_FAILURE
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            record_auto_unlock_failure_state(&mut guard, Instant::now(), outcome);
        }
        match outcome {
            AutoUnlockOutcome::Unlocked => {
                clear_recent_lock_on_close_before(attempt_started);
                log::info!("macOS Keychain auto-unlock verified unlocked under Privacy Guard");
            }
            AutoUnlockOutcome::SkippedNotLocked => {
                log::info!("macOS screen was already unlocked before auto-unlock submit");
            }
            AutoUnlockOutcome::FailedWrongOrBlocked => {
                log::warn!(
                    "macOS Keychain auto-unlock did not unlock screen within grace period; entering {}s failure cooldown",
                    AUTO_UNLOCK_COOLDOWN.as_secs()
                );
            }
            AutoUnlockOutcome::AbortedAfterSubmit => {
                log::info!("macOS Keychain auto-unlock aborted after Return submit (keeping fail-closed lock state)");
            }
            _ => {
                log::info!("macOS Keychain auto-unlock aborted before Return submit");
            }
        }
        outcome
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (expected_epoch, pre_key_delay_ms, &LAST_AUTO_UNLOCK_FAILURE);
        AutoUnlockOutcome::AbortedBeforeSubmit
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn privacy_guard_defaults_to_on_and_disables_only_on_explicit_n() {
        assert!(parse_privacy_guard_enabled(""));
        assert!(parse_privacy_guard_enabled("Y"));
        assert!(parse_privacy_guard_enabled("y"));
        assert!(!parse_privacy_guard_enabled("N"));
        assert!(!parse_privacy_guard_enabled(" n "));
    }

    #[test]
    fn privacy_display_mode_defaults_to_wallpaper() {
        assert!(parse_privacy_display_uses_wallpaper(""));
        assert!(parse_privacy_display_uses_wallpaper("wallpaper"));
        assert!(!parse_privacy_display_uses_wallpaper("black"));
        assert!(!parse_privacy_display_uses_wallpaper("BLACK"));
    }

    #[test]
    fn client_disable_policy_allows_owner_and_direct_but_denies_shared() {
        assert!(can_client_disable_privacy_guard(true, Some("owner")));
        assert!(can_client_disable_privacy_guard(true, None));
        assert!(!can_client_disable_privacy_guard(true, Some("shared")));
        assert!(can_client_disable_privacy_guard(false, Some("shared")));
    }

    #[test]
    fn exit_hotkey_presets_parse_deterministically() {
        let def = parse_exit_hotkey("");
        assert_eq!(def.preset, PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_P);
        assert_eq!(def.key_code, MAC_VK_ANSI_P);
        assert!(def.enabled);
        assert_eq!(def.label, "⌃⌥⌘P");

        let alt_x = parse_exit_hotkey(PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_X);
        assert_eq!(alt_x.key_code, MAC_VK_ANSI_X);
        assert_eq!(
            alt_x.modifier_mask,
            CG_FLAG_CONTROL | CG_FLAG_ALTERNATE | CG_FLAG_COMMAND
        );
        assert!(alt_x.enabled);
        assert_eq!(alt_x.label, "⌃⌥⌘X");

        // Legacy reserved macOS Force Quit shortcut safely falls back to default ⌃⌥⌘P.
        let legacy = parse_exit_hotkey("opt+cmd+esc");
        assert_eq!(legacy.preset, PRIVACY_EXIT_HOTKEY_CTRL_OPT_CMD_P);
        assert_eq!(legacy.label, "⌃⌥⌘P");

        let none = parse_exit_hotkey(PRIVACY_EXIT_HOTKEY_NONE);
        assert!(!none.enabled);
        assert_eq!(none.label, "");
    }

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
    fn lock_on_close_locks_for_privacy_guard_or_auto_unlocked_session_unless_reconnected() {
        // Default privacy_lock_on_exit=true: guarded session closing with lock=false MUST still lock.
        assert!(should_lock_on_close(
            true, false, false, false, false, true, false, true
        ));
        // Default privacy_lock_on_exit=true: auto-unlocked session MUST still lock on disconnect.
        assert!(should_lock_on_close(
            true, false, false, false, false, false, true, true
        ));
        // When user explicitly disables privacy_lock_on_exit=false: privacy guard and auto-unlocked
        // sessions lift the shield without locking the screen on disconnect.
        assert!(!should_lock_on_close(
            true, false, false, false, false, true, false, false
        ));
        assert!(!should_lock_on_close(
            true, false, false, false, false, false, true, false
        ));
        assert!(!should_lock_on_close(
            true, false, false, false, false, true, true, false
        ));
        // Legacy controller-requested lock_after_session_end MUST NOT override
        // host privacy_lock_on_exit=false.
        assert!(!should_lock_on_close(
            true, false, true, true, true, true, false, false
        ));
        // Reconnected session MUST NOT lock.
        assert!(!should_lock_on_close(
            true, true, true, true, true, true, true, true
        ));
        // Unauthorized session MUST NEVER lock.
        assert!(!should_lock_on_close(
            false, false, true, true, true, true, true, true
        ));
        // Non-guarded, non-auto-unlocked session does NOT lock via legacy
        // controller lock_after_session_end either (explicit LockScreen only).
        assert!(!should_lock_on_close(
            true, false, true, true, true, false, false, true
        ));
        assert!(!should_lock_on_close(
            true, false, false, true, true, false, false, true
        ));
    }

    #[test]
    fn parse_and_validate_privacy_lock_on_exit_option() {
        // Default OFF when unset ("") so disconnecting lifts privacy shield without locking.
        assert!(!parse_privacy_lock_on_exit_enabled(""));
        assert!(parse_privacy_lock_on_exit_enabled("Y"));
        assert!(parse_privacy_lock_on_exit_enabled("y"));
        assert!(parse_privacy_lock_on_exit_enabled(" y "));
        assert!(!parse_privacy_lock_on_exit_enabled("N"));
        assert!(!parse_privacy_lock_on_exit_enabled(" n "));
        assert!(is_privacy_guard_config_option(OPTION_KAPI_PRIVACY_LOCK_ON_EXIT));
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_LOCK_ON_EXIT, "").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_LOCK_ON_EXIT, "Y").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_LOCK_ON_EXIT, "N").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_LOCK_ON_EXIT, "false").is_err());
    }

    #[test]
    fn scrub_removes_secret_and_status_options_only() {
        let mut map = HashMap::from([
            (OPTION_KAPI_PRIVACY_GUARD.to_owned(), "Y".to_owned()),
            (OPTION_KAPI_PRIVACY_DISPLAY_MODE.to_owned(), "wallpaper".to_owned()),
            (OPTION_KAPI_PRIVACY_EXIT_HOTKEY.to_owned(), "ctrl+opt+cmd+p".to_owned()),
            (OPTION_KAPI_AUTO_UNLOCK_ENABLED.to_owned(), "Y".to_owned()),
            (OPTION_KAPI_AUTO_UNLOCK_PASSWORD.to_owned(), "secret".to_owned()),
            (OPTION_KAPI_AUTO_UNLOCK_PASSWORD_SET.to_owned(), "Y".to_owned()),
            ("other".to_owned(), "v".to_owned()),
        ]);
        scrub_auto_unlock_secret_options(&mut map);
        assert!(!map.contains_key(OPTION_KAPI_AUTO_UNLOCK_PASSWORD));
        assert!(!map.contains_key(OPTION_KAPI_AUTO_UNLOCK_PASSWORD_SET));
        assert_eq!(map.get(OPTION_KAPI_PRIVACY_GUARD).map(String::as_str), Some("Y"));
        assert_eq!(
            map.get(OPTION_KAPI_PRIVACY_DISPLAY_MODE).map(String::as_str),
            Some("wallpaper")
        );
        assert_eq!(map.get("other").map(String::as_str), Some("v"));
    }

    #[test]
    fn auto_unlock_cooldown_only_triggers_on_failure_and_clears_on_success() {
        let mut last_failure = None;
        let t0 = Instant::now();
        // Fresh attempt allowed.
        assert!(try_claim_auto_unlock_slot(
            &mut last_failure,
            t0,
            AUTO_UNLOCK_COOLDOWN
        ));
        // Successful unlock clears cooldown so rapid disconnect -> reconnect works immediately.
        record_auto_unlock_failure_state(&mut last_failure, t0, AutoUnlockOutcome::Unlocked);
        assert!(try_claim_auto_unlock_slot(
            &mut last_failure,
            t0 + Duration::from_secs(2),
            AUTO_UNLOCK_COOLDOWN
        ));
        // Failed unlock activates the 15s anti-lockout cooldown.
        record_auto_unlock_failure_state(
            &mut last_failure,
            t0 + Duration::from_secs(2),
            AutoUnlockOutcome::FailedWrongOrBlocked,
        );
        assert!(!try_claim_auto_unlock_slot(
            &mut last_failure,
            t0 + Duration::from_secs(7),
            AUTO_UNLOCK_COOLDOWN
        ));
        assert!(!try_claim_auto_unlock_slot(
            &mut last_failure,
            t0 + Duration::from_secs(16),
            AUTO_UNLOCK_COOLDOWN
        ));
        // Allowed again once 15s failure cooldown elapses.
        assert!(try_claim_auto_unlock_slot(
            &mut last_failure,
            t0 + Duration::from_secs(17),
            AUTO_UNLOCK_COOLDOWN
        ));
        // Aborted attempts (before or after submit) do not activate or extend failure cooldown.
        let mut aborted_state = None;
        record_auto_unlock_failure_state(
            &mut aborted_state,
            t0,
            AutoUnlockOutcome::AbortedBeforeSubmit,
        );
        record_auto_unlock_failure_state(
            &mut aborted_state,
            t0,
            AutoUnlockOutcome::AbortedAfterSubmit,
        );
        assert!(try_claim_auto_unlock_slot(
            &mut aborted_state,
            t0 + Duration::from_secs(1),
            AUTO_UNLOCK_COOLDOWN
        ));
        // Submitted epoch tracking never matches epoch 0 and tracks exact epochs.
        assert!(!epoch_has_submitted_auto_unlock(0));
        LAST_AUTO_UNLOCK_SUBMITTED_EPOCH.store(42, Ordering::Release);
        assert!(epoch_has_submitted_auto_unlock(42));
        assert!(!epoch_has_submitted_auto_unlock(43));
        LAST_AUTO_UNLOCK_SUBMITTED_EPOCH.store(0, Ordering::Release);

        // Refcounted epoch auto-unlock latch preserves concurrent/latched attempts across aborts.
        begin_epoch_auto_unlock(0);
        assert!(!is_epoch_auto_unlocked(0));
        begin_epoch_auto_unlock(100);
        begin_epoch_auto_unlock(100);
        assert!(is_epoch_auto_unlocked(100));
        // Aborting one concurrent attempt MUST NOT erase a sibling attempt on the same epoch.
        abort_epoch_auto_unlock(100);
        assert!(is_epoch_auto_unlocked(100));
        // Committing latches the epoch permanently even if another abort arrives later.
        commit_epoch_auto_unlock(100);
        assert!(is_epoch_auto_unlocked(100));
        abort_epoch_auto_unlock(100);
        assert!(is_epoch_auto_unlocked(100));
        // Pure pre-submit abort with zero sibling attempts clears cleanly.
        begin_epoch_auto_unlock(101);
        assert!(is_epoch_auto_unlocked(101));
        abort_epoch_auto_unlock(101);
        assert!(!is_epoch_auto_unlocked(101));
    }

    #[test]
    fn auto_unlock_pre_key_delay_pads_recent_lock_screen_animation() {
        assert_eq!(compute_auto_unlock_pre_key_delay_ms(None), 220);
        assert_eq!(
            compute_auto_unlock_pre_key_delay_ms(Some(Duration::from_secs(2))),
            220
        );
        assert_eq!(
            compute_auto_unlock_pre_key_delay_ms(Some(Duration::from_millis(50))),
            600
        );
        assert_eq!(
            compute_auto_unlock_pre_key_delay_ms(Some(Duration::from_millis(300))),
            400
        );
        assert_eq!(
            compute_auto_unlock_pre_key_delay_ms(Some(Duration::from_millis(600))),
            220
        );
    }

    #[test]
    fn option_validation_checks_privacy_guard_modes_hotkeys_and_wallpaper_paths() {
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_GUARD, "Y").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_GUARD, "N").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_GUARD, "").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_GUARD, "true").is_err());

        assert!(validate_privacy_guard_option_value(OPTION_KAPI_AUTO_UNLOCK_ENABLED, "Y").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_AUTO_UNLOCK_ENABLED, "").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_AUTO_UNLOCK_ENABLED, "N").is_err());

        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_DISPLAY_MODE, "wallpaper").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_DISPLAY_MODE, "black").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_DISPLAY_MODE, "blur").is_err());

        for preset in ["", "default", "update", "terminal", "capy", "clock", "aurora", "custom"] {
            assert!(validate_privacy_guard_option_value(
                OPTION_KAPI_PRIVACY_WALLPAPER_PRESET,
                preset
            )
            .is_ok());
        }
        assert!(validate_privacy_guard_option_value(
            OPTION_KAPI_PRIVACY_WALLPAPER_PRESET,
            "matrix"
        )
        .is_err());

        assert_eq!(resolve_effective_wallpaper_preset("", false), "default");
        assert_eq!(resolve_effective_wallpaper_preset("", true), "custom");
        assert_eq!(resolve_effective_wallpaper_preset("custom", false), "default");
        assert_eq!(resolve_effective_wallpaper_preset("custom", true), "custom");
        assert_eq!(resolve_effective_wallpaper_preset("capy", true), "capy");
        assert_eq!(resolve_effective_wallpaper_preset("clock", false), "clock");

        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_EXIT_HOTKEY, "ctrl+opt+cmd+p").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_EXIT_HOTKEY, "none").is_ok());
        assert!(validate_privacy_guard_option_value(OPTION_KAPI_PRIVACY_EXIT_HOTKEY, "cmd+q").is_err());

        assert!(validate_wallpaper_path_value("", false).is_ok());
        assert!(validate_wallpaper_path_value("/Users/test/bg.png", false).is_ok());
        assert!(validate_wallpaper_path_value("relative/bg.png", false).is_err());
        assert!(validate_wallpaper_path_value("/Users/test/bg.svg", false).is_err());

        #[cfg(unix)]
        {
            let dir = std::env::temp_dir().join(format!(
                "kapi_wallpaper_test_{}",
                std::process::id()
            ));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            let real_img = dir.join("real.png");
            let link_img = dir.join("link.png");
            std::fs::write(&real_img, b"fake-png-bytes").unwrap();
            std::os::unix::fs::symlink(&real_img, &link_img).unwrap();
            assert!(validate_wallpaper_path_value(real_img.to_str().unwrap(), true).is_ok());
            assert!(validate_wallpaper_path_value(link_img.to_str().unwrap(), true).is_err());
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    #[test]
    fn remote_auto_unlock_access_enforces_owner_scope_and_prelogin_boundaries() {
        // All gates satisfied.
        assert_eq!(
            evaluate_remote_auto_unlock_access(true, true, true, Some("owner"), true, false),
            Ok(())
        );
        // Unsupported platform rejected.
        assert_eq!(
            evaluate_remote_auto_unlock_access(false, true, true, Some("owner"), true, false),
            Err(ERR_REMOTE_UNLOCK_UNSUPPORTED_PLATFORM)
        );
        // Unencrypted transport MUST be rejected.
        assert_eq!(
            evaluate_remote_auto_unlock_access(true, false, true, Some("owner"), true, false),
            Err(ERR_REMOTE_UNLOCK_INSECURE_SESSION)
        );
        // Shared colleague ticket MUST be rejected.
        assert_eq!(
            evaluate_remote_auto_unlock_access(true, true, true, Some("shared"), true, false),
            Err(ERR_REMOTE_UNLOCK_UNAUTHORIZED_SCOPE)
        );
        // Password-only / non-ticket connection MUST be rejected.
        assert_eq!(
            evaluate_remote_auto_unlock_access(true, true, true, None, true, false),
            Err(ERR_REMOTE_UNLOCK_UNAUTHORIZED_SCOPE)
        );
        // Unauthenticated or non-remote connection MUST be rejected.
        assert_eq!(
            evaluate_remote_auto_unlock_access(true, true, false, Some("owner"), true, false),
            Err(ERR_REMOTE_UNLOCK_UNAUTHORIZED_SCOPE)
        );
        // Keyboard disabled (host view-only) MUST be rejected.
        assert_eq!(
            evaluate_remote_auto_unlock_access(true, true, true, Some("owner"), false, false),
            Err(ERR_REMOTE_UNLOCK_UNAUTHORIZED_SCOPE)
        );
        // FileVault / prelogin boot screen MUST be rejected with explicit code.
        assert_eq!(
            evaluate_remote_auto_unlock_access(true, true, true, Some("owner"), true, true),
            Err(ERR_REMOTE_UNLOCK_PRELOGIN_UNSUPPORTED)
        );
    }

    #[test]
    fn remote_auto_unlock_username_password_and_request_id_validation() {
        assert_eq!(
            validate_remote_auto_unlock_username("miyongpeng", "miyongpeng"),
            Ok(())
        );
        assert_eq!(
            validate_remote_auto_unlock_username(" miyongpeng ", "miyongpeng"),
            Ok(())
        );
        assert_eq!(
            validate_remote_auto_unlock_username("", "miyongpeng"),
            Err(ERR_REMOTE_UNLOCK_USERNAME_MISMATCH)
        );
        assert_eq!(
            validate_remote_auto_unlock_username("other", "miyongpeng"),
            Err(ERR_REMOTE_UNLOCK_USERNAME_MISMATCH)
        );
        assert_eq!(
            validate_remote_auto_unlock_username("miyongpeng", ""),
            Err(ERR_REMOTE_UNLOCK_OD_VERIFY_FAILED)
        );

        assert_eq!(validate_remote_auto_unlock_password("s3cr3t"), Ok(()));
        assert_eq!(
            validate_remote_auto_unlock_password(""),
            Err(ERR_REMOTE_UNLOCK_EMPTY_PASSWORD)
        );
        assert_eq!(
            validate_remote_auto_unlock_password("abc\0def"),
            Err(ERR_REMOTE_UNLOCK_INVALID_PASSWORD)
        );
        let too_long = "x".repeat(MAX_REMOTE_AUTO_UNLOCK_PASSWORD_BYTES + 1);
        assert_eq!(
            validate_remote_auto_unlock_password(&too_long),
            Err(ERR_REMOTE_UNLOCK_INVALID_PASSWORD)
        );

        assert_eq!(sanitize_remote_auto_unlock_request_id("  req-1  "), "req-1");
        let long_id = "你".repeat(60);
        let sanitized = sanitize_remote_auto_unlock_request_id(&long_id);
        assert!(sanitized.len() <= MAX_REMOTE_AUTO_UNLOCK_REQUEST_ID_BYTES);
        assert!(sanitized.is_char_boundary(sanitized.len()));
    }

    #[test]
    fn remote_auto_unlock_prompt_recommendation_matrix() {
        // Locked + not configured -> prompt with not_configured.
        assert_eq!(
            compute_remote_auto_unlock_prompt(true, true, false, false, false),
            (true, KAPI_REMOTE_AUTO_UNLOCK_PROMPT_NOT_CONFIGURED)
        );
        // Locked + saved password failed -> prompt with saved_password_failed even if configured.
        assert_eq!(
            compute_remote_auto_unlock_prompt(true, true, false, true, true),
            (true, KAPI_REMOTE_AUTO_UNLOCK_PROMPT_SAVED_PASSWORD_FAILED)
        );
        // Locked + configured + no failure -> do not nag.
        assert_eq!(
            compute_remote_auto_unlock_prompt(true, true, false, true, false),
            (false, "")
        );
        // Unlocked desktop -> never auto-prompt.
        assert_eq!(
            compute_remote_auto_unlock_prompt(true, false, false, false, false),
            (false, "")
        );
        // Prelogin/FileVault -> never auto-prompt.
        assert_eq!(
            compute_remote_auto_unlock_prompt(true, true, true, false, false),
            (false, "")
        );
        // Unsupported host -> never auto-prompt.
        assert_eq!(
            compute_remote_auto_unlock_prompt(false, true, false, false, false),
            (false, "")
        );
    }

    #[test]
    fn remote_enroll_rate_limiter_allows_typos_then_enforces_cooldown_and_resets_on_success() {
        let mut limiter = RemoteEnrollRateLimiter::default();
        let t0 = Instant::now();
        assert!(limiter.check_allowed(t0));
        limiter.record_wrong_password(t0);
        assert!(limiter.check_allowed(t0 + Duration::from_secs(1)));
        limiter.record_wrong_password(t0 + Duration::from_secs(1));
        assert!(limiter.check_allowed(t0 + Duration::from_secs(2)));
        // 3rd consecutive wrong password triggers 30s lockout.
        limiter.record_wrong_password(t0 + Duration::from_secs(2));
        assert!(!limiter.check_allowed(t0 + Duration::from_secs(3)));
        assert!(!limiter.check_allowed(t0 + Duration::from_secs(31)));
        // Expires cleanly after REMOTE_ENROLL_COOLDOWN.
        assert!(limiter.check_allowed(t0 + Duration::from_secs(33)));
        // Success resets counter so partial failures do not accumulate forever.
        limiter.record_wrong_password(t0 + Duration::from_secs(34));
        limiter.record_wrong_password(t0 + Duration::from_secs(35));
        limiter.record_success();
        limiter.record_wrong_password(t0 + Duration::from_secs(36));
        assert!(limiter.check_allowed(t0 + Duration::from_secs(37)));
    }

    #[test]
    fn zeroize_string_bytes_and_c_bytes_allocate_once_and_clear_buffer() {
        let mut s = String::from("super-secret-password");
        zeroize_string_bytes(&mut s);
        assert!(s.is_empty());

        let c_bytes = ZeroizingCBytes::from_str_nul("abc123");
        assert_eq!(c_bytes.0.len(), 7);
        assert_eq!(c_bytes.0.capacity(), 7);
        assert_eq!(c_bytes.0[6], 0);
        drop(c_bytes);
    }
}

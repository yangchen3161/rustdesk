//! Phase 2 launchd plist templates & atomic writer for `kapidesk-daemon --write-plists`.
//!
//! Renders and writes all three split-architecture plists atomically:
//! - `/Library/LaunchDaemons/com.carriez.RustDesk_service.plist` (`kapidesk-daemon` + MachService `work.kapi.kapidesk.daemon`)
//! - `/Library/LaunchAgents/com.carriez.RustDesk_server.plist` (`kapidesk-server` + MachService `work.kapi.kapidesk.agent`)
//! - `/Library/LaunchAgents/work.kapi.kapidesk.tray.plist` (`kapidesk-tray` lightweight isolated helper)

use hbb_common::{anyhow::bail, ResultType};
use std::path::{Component, Path, PathBuf};

pub const DAEMON_PLIST_PATH: &str = "/Library/LaunchDaemons/com.carriez.RustDesk_service.plist";
pub const AGENT_PLIST_PATH: &str = "/Library/LaunchAgents/com.carriez.RustDesk_server.plist";
pub const TRAY_PLIST_PATH: &str = "/Library/LaunchAgents/work.kapi.kapidesk.tray.plist";

pub const DAEMON_LABEL: &str = "com.carriez.RustDesk_service";
pub const AGENT_LABEL: &str = "com.carriez.RustDesk_server";
pub const TRAY_LABEL: &str = "work.kapi.kapidesk.tray";

const DEFAULT_BUNDLE_ID: &str = "work.kapi.kapidesk";

pub fn resolve_app_bundle_from_exe(exe: &Path) -> Option<PathBuf> {
    let mut comps = exe.components();
    if comps.next() != Some(Component::RootDir) {
        return None;
    }
    if comps.next() != Some(Component::Normal(std::ffi::OsStr::new("Applications"))) {
        return None;
    }
    let Component::Normal(bundle_os) = comps.next()? else {
        return None;
    };
    let bundle_name = bundle_os.to_str()?;
    if !bundle_name.ends_with(".app") || bundle_name.contains("..") {
        return None;
    }
    if comps.next() != Some(Component::Normal(std::ffi::OsStr::new("Contents"))) {
        return None;
    }
    if comps.next() != Some(Component::Normal(std::ffi::OsStr::new("MacOS"))) {
        return None;
    }
    let Component::Normal(bin) = comps.next()? else {
        return None;
    };
    if bin.is_empty() || comps.next().is_some() {
        return None;
    }
    Some(PathBuf::from("/Applications").join(bundle_name))
}

pub fn active_app_bundle() -> PathBuf {
    if let Ok(exe) = std::env::current_exe() {
        if let Some(bundle) = resolve_app_bundle_from_exe(&exe) {
            return bundle;
        }
    }
    if Path::new("/Applications/KapiDesk.app").is_dir() {
        PathBuf::from("/Applications/KapiDesk.app")
    } else {
        PathBuf::from("/Applications/RustDesk.app")
    }
}

pub fn render_daemon_plist(app_bundle: &Path, bundle_id: &str) -> String {
    let macos_dir = app_bundle.join("Contents/MacOS");
    let exe = macos_dir.join("kapidesk-daemon");
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
    <dict>
        <key>Label</key>
        <string>{DAEMON_LABEL}</string>
        <key>AssociatedBundleIdentifiers</key>
        <string>{bundle_id}</string>
        <key>MachServices</key>
        <dict>
            <key>{mach_daemon}</key>
            <true/>
        </dict>
        <key>KeepAlive</key>
        <true/>
        <key>ThrottleInterval</key>
        <integer>1</integer>
        <key>RunAtLoad</key>
        <true/>
        <key>ProgramArguments</key>
        <array>
            <string>{exe}</string>
        </array>
        <key>WorkingDirectory</key>
        <string>{wd}/</string>
        <key>ProcessType</key>
        <string>Interactive</string>
        <key>Nice</key>
        <integer>-10</integer>
        <key>LegacyTimers</key>
        <true/>
        <key>LowPriorityIO</key>
        <false/>
        <key>LowPriorityBackgroundIO</key>
        <false/>
        <key>ExitTimeOut</key>
        <integer>5</integer>
        <key>StandardErrorPath</key>
        <string>/dev/null</string>
        <key>StandardOutPath</key>
        <string>/dev/null</string>
    </dict>
</plist>
"#,
        mach_daemon = kapidesk_xpc::MACH_SERVICE_DAEMON,
        exe = exe.display(),
        wd = macos_dir.display(),
    )
}

pub fn render_agent_plist(app_bundle: &Path, bundle_id: &str) -> String {
    let macos_dir = app_bundle.join("Contents/MacOS");
    let exe = macos_dir.join("kapidesk-server");
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
    <dict>
        <key>Label</key>
        <string>{AGENT_LABEL}</string>
        <key>AssociatedBundleIdentifiers</key>
        <string>{bundle_id}</string>
        <key>MachServices</key>
        <dict>
            <key>{mach_agent}</key>
            <true/>
        </dict>
        <key>LimitLoadToSessionType</key>
        <array>
            <string>LoginWindow</string>
            <string>Aqua</string>
        </array>
        <key>KeepAlive</key>
        <true/>
        <key>ThrottleInterval</key>
        <integer>1</integer>
        <key>RunAtLoad</key>
        <true/>
        <key>ProgramArguments</key>
        <array>
            <string>{exe}</string>
            <string>--server</string>
        </array>
        <key>WorkingDirectory</key>
        <string>{wd}/</string>
        <key>ProcessType</key>
        <string>Interactive</string>
        <key>Nice</key>
        <integer>-10</integer>
        <key>LegacyTimers</key>
        <true/>
        <key>LowPriorityIO</key>
        <false/>
        <key>LowPriorityBackgroundIO</key>
        <false/>
        <key>ExitTimeOut</key>
        <integer>5</integer>
        <key>StandardErrorPath</key>
        <string>/dev/null</string>
        <key>StandardOutPath</key>
        <string>/dev/null</string>
    </dict>
</plist>
"#,
        mach_agent = kapidesk_xpc::MACH_SERVICE_AGENT,
        exe = exe.display(),
        wd = macos_dir.display(),
    )
}

pub fn render_tray_plist(app_bundle: &Path, bundle_id: &str) -> String {
    let macos_dir = app_bundle.join("Contents/MacOS");
    let exe = macos_dir.join("kapidesk-tray");
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
    <dict>
        <key>Label</key>
        <string>{TRAY_LABEL}</string>
        <key>AssociatedBundleIdentifiers</key>
        <string>{bundle_id}</string>
        <key>LimitLoadToSessionType</key>
        <array>
            <string>Aqua</string>
        </array>
        <key>KeepAlive</key>
        <true/>
        <key>ThrottleInterval</key>
        <integer>2</integer>
        <key>RunAtLoad</key>
        <true/>
        <key>ProgramArguments</key>
        <array>
            <string>{exe}</string>
        </array>
        <key>WorkingDirectory</key>
        <string>{wd}/</string>
        <key>ProcessType</key>
        <string>Interactive</string>
        <key>ExitTimeOut</key>
        <integer>5</integer>
        <key>StandardErrorPath</key>
        <string>/dev/null</string>
        <key>StandardOutPath</key>
        <string>/dev/null</string>
    </dict>
</plist>
"#,
        exe = exe.display(),
        wd = macos_dir.display(),
    )
}

#[cfg(unix)]
fn write_file_atomically(path: &str, body: &str) -> ResultType<()> {
    use std::io::Write;
    use std::os::unix::fs::PermissionsExt;

    let tmp = format!("{path}.tmp.{}", std::process::id());
    let res = (|| {
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)?;
        f.set_permissions(std::fs::Permissions::from_mode(0o644))?;
        f.write_all(body.as_bytes())?;
        f.sync_all()?;
        std::fs::rename(&tmp, path)?;
        Ok::<(), std::io::Error>(())
    })();
    if res.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    res.map_err(Into::into)
}

pub fn write_all_plists() -> ResultType<()> {
    let bundle = active_app_bundle();
    write_all_plists_for_bundle(&bundle)
}

pub fn write_all_plists_for_bundle(bundle: &Path) -> ResultType<()> {
    #[cfg(not(unix))]
    {
        let _ = bundle;
        bail!("launchd plists are macOS-only");
    }
    #[cfg(unix)]
    {
        if !bundle.is_dir() {
            bail!("app bundle does not exist: {}", bundle.display());
        }
        write_file_atomically(DAEMON_PLIST_PATH, &render_daemon_plist(bundle, DEFAULT_BUNDLE_ID))?;
        write_file_atomically(AGENT_PLIST_PATH, &render_agent_plist(bundle, DEFAULT_BUNDLE_ID))?;
        write_file_atomically(TRAY_PLIST_PATH, &render_tray_plist(bundle, DEFAULT_BUNDLE_ID))?;
        Ok(())
    }
}

/// Validates whether a LaunchDaemon plist already uses the latest Phase 2
/// `kapidesk-daemon` executable, `work.kapi.kapidesk.daemon` MachService,
/// and anti-throttling scheduling keys (`Nice`, `LegacyTimers`, `ExitTimeOut`).
pub fn is_phase2_daemon_plist(content: &str, bundle: &Path) -> bool {
    let expected_exe = bundle.join("Contents/MacOS/kapidesk-daemon");
    let expected_str = format!("<string>{}</string>", expected_exe.display());
    content.contains(&expected_str)
        && content.contains(kapidesk_xpc::MACH_SERVICE_DAEMON)
        && content.contains("<key>Nice</key>")
        && content.contains("<key>LegacyTimers</key>")
        && content.contains("<key>ExitTimeOut</key>")
}

/// During disk shedding either helper can still be the loaded LaunchAgent.
pub fn is_agent_plist_targeting_headless(content: &str, bundle: &Path) -> bool {
    ["kapidesk-server", "kapidesk-agent"].iter().any(|name| {
        let exe = bundle.join("Contents/MacOS").join(name);
        content.contains(&format!("<string>{}</string>", exe.display()))
    })
}

pub fn is_phase2_agent_plist(content: &str, bundle: &Path) -> bool {
    let exe = bundle.join("Contents/MacOS/kapidesk-server");
    content.contains(&format!("<string>{}</string>", exe.display()))
        && content.contains("<key>MachServices</key>")
        && content.contains(&format!("<key>{}</key>", kapidesk_xpc::MACH_SERVICE_AGENT))
        && content
            .split_once("<key>Nice</key>")
            .is_some_and(|(_, value)| value.trim_start().starts_with("<integer>-10</integer>"))
        && content.contains("<key>LegacyTimers</key>")
        && content.contains("<key>ExitTimeOut</key>")
}

/// Validates whether the isolated tray LaunchAgent plist references the Phase 2
/// `kapidesk-tray` executable and `ExitTimeOut`.
pub fn is_phase2_tray_plist(content: &str, bundle: &Path) -> bool {
    let expected_exe = bundle.join("Contents/MacOS/kapidesk-tray");
    let expected_str = format!("<string>{}</string>", expected_exe.display());
    content.contains(&expected_str) && content.contains("<key>ExitTimeOut</key>")
}

#[cfg(unix)]
pub fn read_plist_bounded(path: &Path) -> Option<String> {
    use std::io::Read;
    use std::os::unix::fs::OpenOptionsExt;

    let f = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    let meta = f.metadata().ok()?;
    if !meta.file_type().is_file() || meta.len() > 128 * 1024 {
        return None;
    }
    let mut buf = Vec::with_capacity(meta.len() as usize);
    f.take(128 * 1024 + 1).read_to_end(&mut buf).ok()?;
    if buf.len() > 128 * 1024 {
        return None;
    }
    String::from_utf8(buf).ok()
}

#[cfg(unix)]
struct OwnedFd(libc::c_int);

#[cfg(unix)]
impl Drop for OwnedFd {
    fn drop(&mut self) {
        if self.0 >= 0 {
            unsafe {
                libc::close(self.0);
            }
        }
    }
}

#[cfg(unix)]
fn open_owned_dir_nofollow(parent_fd: Option<libc::c_int>, name: &str, expected_uid: u32) -> Option<OwnedFd> {
    let c_name = std::ffi::CString::new(name).ok()?;
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let fd = match parent_fd {
        Some(pfd) => unsafe { libc::openat(pfd, c_name.as_ptr(), flags) },
        None => unsafe { libc::open(c_name.as_ptr(), flags) },
    };
    if fd < 0 {
        return None;
    }
    let guard = OwnedFd(fd);
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(guard.0, &mut st) } != 0 {
        return None;
    }
    if (st.st_mode & libc::S_IFMT) != libc::S_IFDIR || st.st_uid != expected_uid {
        return None;
    }
    Some(guard)
}

/// Safely removes a stale legacy per-user
/// `~/Library/LaunchAgents/com.carriez.RustDesk_server.plist` so it cannot shadow
/// `/Library/LaunchAgents/com.carriez.RustDesk_server.plist`.
///
/// Walks `home_dir -> Library -> LaunchAgents` with `O_DIRECTORY | O_NOFOLLOW`
/// and verifies every directory + the target regular file are owned by the
/// non-root `expected_uid`, eliminating both intermediate-symlink traversal and
/// TOCTOU root-unlink races.
pub fn remove_stale_user_agent_plist(home_dir: &str, expected_uid: u32) -> bool {
    if home_dir.is_empty() || expected_uid == 0 || !home_dir.starts_with('/') {
        return false;
    }
    #[cfg(unix)]
    {
        let Some(home_fd) = open_owned_dir_nofollow(None, home_dir, expected_uid) else {
            return false;
        };
        let Some(lib_fd) = open_owned_dir_nofollow(Some(home_fd.0), "Library", expected_uid) else {
            return false;
        };
        let Some(la_fd) =
            open_owned_dir_nofollow(Some(lib_fd.0), "LaunchAgents", expected_uid)
        else {
            return false;
        };
        let filename = format!("{AGENT_LABEL}.plist");
        let Ok(c_file) = std::ffi::CString::new(filename) else {
            return false;
        };
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe {
            libc::fstatat(la_fd.0, c_file.as_ptr(), &mut st, libc::AT_SYMLINK_NOFOLLOW)
        } != 0
        {
            return false;
        }
        if (st.st_mode & libc::S_IFMT) != libc::S_IFREG || st.st_uid != expected_uid {
            return false;
        }
        unsafe { libc::unlinkat(la_fd.0, c_file.as_ptr(), 0) == 0 }
    }
    #[cfg(not(unix))]
    {
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rendered_plists_contain_mach_services_and_headless_binaries() {
        let app = PathBuf::from("/Applications/KapiDesk.app");
        let daemon = render_daemon_plist(&app, "work.kapi.kapidesk");
        let agent = render_agent_plist(&app, "work.kapi.kapidesk");
        let tray = render_tray_plist(&app, "work.kapi.kapidesk");

        assert!(daemon.contains("kapidesk-daemon"));
        assert!(daemon.contains("work.kapi.kapidesk.daemon"));
        assert!(daemon.contains("<key>KeepAlive</key>\n        <true/>"));
        assert!(daemon.contains("<key>ProcessType</key>\n        <string>Interactive</string>"));
        assert!(daemon.contains("<key>Nice</key>\n        <integer>-10</integer>"));
        assert!(daemon.contains("<key>LegacyTimers</key>\n        <true/>"));
        assert!(daemon.contains("<key>LowPriorityIO</key>\n        <false/>"));
        assert!(daemon.contains("<key>LowPriorityBackgroundIO</key>\n        <false/>"));
        assert!(daemon.contains("<key>ExitTimeOut</key>\n        <integer>5</integer>"));
        assert!(is_phase2_daemon_plist(&daemon, &app));

        assert!(agent.contains("/Contents/MacOS/kapidesk-server</string>"));
        assert!(agent.contains("work.kapi.kapidesk.agent"));
        assert!(agent.contains("<string>LoginWindow</string>"));
        assert!(agent.contains("<string>Aqua</string>"));
        assert!(agent.contains("<key>Nice</key>\n        <integer>-10</integer>"));
        assert!(agent.contains("<key>LegacyTimers</key>\n        <true/>"));
        assert!(agent.contains("<key>LowPriorityIO</key>\n        <false/>"));
        assert!(agent.contains("<key>ExitTimeOut</key>\n        <integer>5</integer>"));
        assert!(agent.contains("<string>--server</string>"));
        assert!(is_agent_plist_targeting_headless(&agent, &app));
        assert!(is_phase2_agent_plist(&agent, &app));

        assert!(tray.contains("kapidesk-tray"));
        assert!(tray.contains("work.kapi.kapidesk.tray"));
        assert!(tray.contains("<key>ExitTimeOut</key>\n        <integer>5</integer>"));
        assert!(!tray.contains("LoginWindow"));
        assert!(is_phase2_tray_plist(&tray, &app));

        // Older Phase 2 plists missing LegacyTimers/ExitTimeOut must trigger one-time migration.
        let older_phase2_agent = "<string>/Applications/KapiDesk.app/Contents/MacOS/kapidesk-agent</string><key>work.kapi.kapidesk.agent</key>";
        assert!(is_agent_plist_targeting_headless(older_phase2_agent, &app));
        assert!(!is_phase2_agent_plist(older_phase2_agent, &app));
        for stale in [
            agent.replace("kapidesk-server", "kapidesk-agent"),
            agent.replace("-10", "-5"),
            agent.replace("<key>MachServices</key>", ""),
            agent.replace("<key>LegacyTimers</key>", ""),
            agent.replace("<key>ExitTimeOut</key>", ""),
        ] {
            assert!(is_agent_plist_targeting_headless(&stale, &app));
            assert!(!is_phase2_agent_plist(&stale, &app));
        }
        let older_phase2_daemon = "<string>/Applications/KapiDesk.app/Contents/MacOS/kapidesk-daemon</string><key>work.kapi.kapidesk.daemon</key>";
        assert!(!is_phase2_daemon_plist(older_phase2_daemon, &app));

        let legacy_agent = "<string>/Applications/KapiDesk.app/Contents/MacOS/RustDesk</string><string>--server</string>";
        assert!(!is_agent_plist_targeting_headless(legacy_agent, &app));
        assert!(!is_phase2_agent_plist(legacy_agent, &app));
        let legacy_daemon = "<string>/Applications/KapiDesk.app/Contents/MacOS/service</string>";
        assert!(!is_phase2_daemon_plist(legacy_daemon, &app));
    }

    #[cfg(unix)]
    #[test]
    fn remove_stale_user_agent_plist_enforces_uid_and_refuses_intermediate_or_leaf_symlinks() {
        use std::os::unix::fs::symlink;

        let uid = unsafe { libc::geteuid() };
        if uid == 0 {
            return;
        }
        let base = std::env::temp_dir().join(format!(
            "kapidesk-plist-symlink-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&base);

        // 1. Legitimate regular plist under owned Library/LaunchAgents -> removed.
        let home_ok = base.join("home_ok");
        let la_ok = home_ok.join("Library/LaunchAgents");
        std::fs::create_dir_all(&la_ok).unwrap();
        let plist_ok = la_ok.join(format!("{AGENT_LABEL}.plist"));
        std::fs::write(&plist_ok, b"<plist/>").unwrap();
        // uid == 0 or mismatched uid must be refused.
        assert!(!remove_stale_user_agent_plist(home_ok.to_str().unwrap(), 0));
        assert!(!remove_stale_user_agent_plist(
            home_ok.to_str().unwrap(),
            uid.saturating_add(1)
        ));
        assert!(plist_ok.exists());
        // Matching non-root uid removes it.
        assert!(remove_stale_user_agent_plist(home_ok.to_str().unwrap(), uid));
        assert!(!plist_ok.exists());

        // 2. Intermediate symlink `Library/LaunchAgents -> victim_dir` -> refused, victim untouched.
        let victim_dir = base.join("victim_dir");
        std::fs::create_dir_all(&victim_dir).unwrap();
        let victim_plist = victim_dir.join(format!("{AGENT_LABEL}.plist"));
        std::fs::write(&victim_plist, b"protected").unwrap();
        let home_mid_sym = base.join("home_mid_sym");
        std::fs::create_dir_all(home_mid_sym.join("Library")).unwrap();
        symlink(&victim_dir, home_mid_sym.join("Library/LaunchAgents")).unwrap();
        assert!(!remove_stale_user_agent_plist(
            home_mid_sym.to_str().unwrap(),
            uid
        ));
        assert!(victim_plist.exists());

        // 3. Leaf symlink `com.carriez.RustDesk_server.plist -> victim_file` -> refused.
        let home_leaf_sym = base.join("home_leaf_sym");
        let la_leaf = home_leaf_sym.join("Library/LaunchAgents");
        std::fs::create_dir_all(&la_leaf).unwrap();
        symlink(&victim_plist, la_leaf.join(format!("{AGENT_LABEL}.plist"))).unwrap();
        assert!(!remove_stale_user_agent_plist(
            home_leaf_sym.to_str().unwrap(),
            uid
        ));
        assert!(victim_plist.exists());

        let _ = std::fs::remove_dir_all(&base);
    }
}

//! Phase 2 launchd plist templates & atomic writer for `kapidesk-daemon --write-plists`.
//!
//! Renders and writes all three split-architecture plists atomically:
//! - `/Library/LaunchDaemons/com.carriez.RustDesk_service.plist` (`kapidesk-daemon` + MachService `work.kapi.kapidesk.daemon`)
//! - `/Library/LaunchAgents/com.carriez.RustDesk_server.plist` (`kapidesk-agent` + MachService `work.kapi.kapidesk.agent`)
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
    let exe = macos_dir.join("kapidesk-agent");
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
        </array>
        <key>WorkingDirectory</key>
        <string>{wd}/</string>
        <key>ProcessType</key>
        <string>Interactive</string>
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
    #[cfg(not(unix))]
    {
        bail!("launchd plists are macOS-only");
    }
    #[cfg(unix)]
    {
        let bundle = active_app_bundle();
        if !bundle.is_dir() {
            bail!("app bundle does not exist: {}", bundle.display());
        }
        write_file_atomically(DAEMON_PLIST_PATH, &render_daemon_plist(&bundle, DEFAULT_BUNDLE_ID))?;
        write_file_atomically(AGENT_PLIST_PATH, &render_agent_plist(&bundle, DEFAULT_BUNDLE_ID))?;
        write_file_atomically(TRAY_PLIST_PATH, &render_tray_plist(&bundle, DEFAULT_BUNDLE_ID))?;
        Ok(())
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

        assert!(agent.contains("kapidesk-agent"));
        assert!(agent.contains("work.kapi.kapidesk.agent"));
        assert!(agent.contains("<string>LoginWindow</string>"));
        assert!(agent.contains("<string>Aqua</string>"));
        assert!(!agent.contains("--server"));

        assert!(tray.contains("kapidesk-tray"));
        assert!(tray.contains("work.kapi.kapidesk.tray"));
        assert!(!tray.contains("LoginWindow"));
    }
}

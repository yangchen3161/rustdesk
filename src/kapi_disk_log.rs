//! Bounded, non-blocking, disk-pressure-aware logger for background KapiDesk daemons.
//!
//! Avoids two failure modes of default `flexi_logger` modes under 0-byte disk (`ENOSPC`):
//! 1. `WriteMode::Direct` blocks hot threads (RendezvousMediator, IPC, watchdog) on disk I/O.
//! 2. `WriteMode::Async` uses an unbounded channel that can grow RSS under sustained `ENOSPC`,
//!    and `hbb_common::init_log` retains up to 90 x 16 MiB = 1.44 GiB per log directory.
//!
//! `BoundedDiskLogWriter` keeps a small fixed-size channel (`CHANNEL_CAPACITY`), immediately
//! sheds log lines with zero allocation when free disk drops below `LOW_DISK_SHED_BYTES` or a
//! write returns `ENOSPC`/`EROFS`/`EDQUOT`/`EIO`, auto-resumes above `LOW_DISK_RECOVER_BYTES`,
//! and prunes KapiDesk's own oldest log files when disk space is tight.

use hbb_common::{
    config::Config,
    flexi_logger::{opt_format, writers::LogWriter, DeferredNow, Logger, LoggerHandle},
    log::Record,
};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc::{self, RecvTimeoutError, SyncSender, TrySendError},
        Arc, Mutex, OnceLock,
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

const CHANNEL_CAPACITY: usize = 256;
const MAX_LINE_BYTES: usize = 8 * 1024;
const ROTATE_FILE_BYTES: u64 = 16 * 1024 * 1024;
const NORMAL_KEEP_FILES: usize = 8;
const NORMAL_MAX_TOTAL_BYTES: u64 = 128 * 1024 * 1024;
const LOW_DISK_TRIM_BYTES: u64 = 512 * 1024 * 1024;
const LOW_DISK_KEEP_FILES: usize = 2;
const LOW_DISK_MAX_TOTAL_BYTES: u64 = 32 * 1024 * 1024;
const LOW_DISK_SHED_BYTES: u64 = 100 * 1024 * 1024;
const LOW_DISK_RECOVER_BYTES: u64 = 200 * 1024 * 1024;
const DISK_PROBE_INTERVAL: Duration = Duration::from_secs(30);
const LOW_DISK_TRIM_INTERVAL: Duration = Duration::from_secs(300);

const DEFAULT_LOG_SPEC: &str = "debug,reqwest=warn,hyper_util=warn,rustls=warn,webrtc-sctp=warn,webrtc=warn,webrtc_ice::agent::agent_internal=error,webrtc::peer_connection=error,smithay_client_toolkit=warn";

static DISK_LOGGER_HANDLE: OnceLock<Mutex<Option<LoggerHandle>>> = OnceLock::new();
static DISK_LOGGER_INIT_STARTED: AtomicBool = AtomicBool::new(false);

pub(crate) fn should_shed_disk_writes(free_bytes: Option<u64>, currently_shedding: bool) -> bool {
    match free_bytes {
        Some(free) if free < LOW_DISK_SHED_BYTES => true,
        Some(free) if free >= LOW_DISK_RECOVER_BYTES => false,
        Some(_) => currently_shedding,
        None => currently_shedding,
    }
}

pub(crate) fn is_disk_shed_io_error(err: &io::Error) -> bool {
    if err.kind() == io::ErrorKind::PermissionDenied {
        return true;
    }
    if let Some(code) = err.raw_os_error() {
        #[cfg(unix)]
        {
            return matches!(
                code,
                hbb_common::libc::ENOSPC
                    | hbb_common::libc::EROFS
                    | hbb_common::libc::EIO
                    | hbb_common::libc::EACCES
                    | hbb_common::libc::EPERM
                    | hbb_common::libc::EDQUOT
            );
        }
        #[cfg(windows)]
        {
            return matches!(code, 5 | 19 | 39 | 112);
        }
    }
    false
}

pub(crate) fn available_disk_bytes(path: &Path) -> Option<u64> {
    #[cfg(unix)]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        // Walk up to the nearest existing ancestor so statvfs succeeds even if the
        // target log subdirectory has not been created yet.
        let mut probe = path;
        while !probe.exists() {
            match probe.parent() {
                Some(p) if !p.as_os_str().is_empty() => probe = p,
                _ => break,
            }
        }
        let c_path = CString::new(probe.as_os_str().as_bytes()).ok()?;
        let mut vfs: hbb_common::libc::statvfs = unsafe { std::mem::zeroed() };
        let rc = unsafe { hbb_common::libc::statvfs(c_path.as_ptr(), &mut vfs as *mut _) };
        if rc != 0 {
            return None;
        }
        let frag = if vfs.f_frsize > 0 {
            vfs.f_frsize as u64
        } else {
            vfs.f_bsize as u64
        };
        Some((vfs.f_bavail as u64).saturating_mul(frag))
    }
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;

        #[link(name = "kernel32")]
        extern "system" {
            fn GetDiskFreeSpaceExW(
                lp_directory_name: *const u16,
                lp_free_bytes_available_to_caller: *mut u64,
                lp_total_number_of_bytes: *mut u64,
                lp_total_number_of_free_bytes: *mut u64,
            ) -> i32;
        }

        // Walk up to the nearest existing directory so GetDiskFreeSpaceExW works
        // for both regular files (e.g. `Config::file()`) and not-yet-created subdirectories.
        let mut probe = path;
        while !probe.is_dir() {
            match probe.parent() {
                Some(p) if !p.as_os_str().is_empty() => probe = p,
                _ => break,
            }
        }
        if !probe.is_dir() {
            return None;
        }
        let mut wide: Vec<u16> = probe.as_os_str().encode_wide().collect();
        if wide.is_empty() {
            return None;
        }
        // Win32 GetDiskFreeSpaceExW requires a trailing backslash for UNC share roots
        // (e.g. `\\server\share\`) and avoids CWD-relative drive paths (`C:` -> `C:\`).
        if wide.last() != Some(&(b'\\' as u16)) && wide.last() != Some(&(b'/' as u16)) {
            wide.push(b'\\' as u16);
        }
        wide.push(0);
        let mut free_bytes: u64 = 0;
        let ok = unsafe {
            GetDiskFreeSpaceExW(
                wide.as_ptr(),
                &mut free_bytes as *mut u64,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        };
        if ok != 0 {
            Some(free_bytes)
        } else {
            None
        }
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = path;
        None
    }
}

/// Returns `true` when the filesystem backing KapiDesk's config or log directory
/// has dropped below `LOW_DISK_SHED_BYTES` (100 MiB).
pub fn is_host_disk_critically_low() -> bool {
    if let Some(free) = available_disk_bytes(&Config::file()) {
        if free < LOW_DISK_SHED_BYTES {
            return true;
        }
    }
    // On Linux `Config::log_path()` invokes `create_dir_all`, so skip it during
    // a read-only free-space probe (`Config::file()` already probes the user volume).
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    if let Some(free) = available_disk_bytes(&Config::log_path()) {
        if free < LOW_DISK_SHED_BYTES {
            return true;
        }
    }
    false
}

/// Removes oldest regular `.log` files in `dir` (skipping symlinks, directories,
/// and `exclude_file_name`) until at most `keep_files` remain and total size is
/// `<= max_total_bytes`.
pub(crate) fn prune_old_logs_in_dir(
    dir: &Path,
    keep_files: usize,
    max_total_bytes: u64,
    exclude_file_name: Option<&str>,
) -> usize {
    let Ok(entries) = fs::read_dir(dir) else {
        return 0;
    };
    let mut files: Vec<(PathBuf, SystemTime, u64)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if let Some(excluded) = exclude_file_name {
            if path.file_name().and_then(|n| n.to_str()) == Some(excluded) {
                continue;
            }
        }
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.file_type().is_file() {
            continue;
        }
        let is_log = path
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|ext| ext.eq_ignore_ascii_case("log"));
        if !is_log {
            continue;
        }
        let mtime = meta.modified().unwrap_or(UNIX_EPOCH);
        files.push((path, mtime, meta.len()));
    }
    // Sort newest first so we always keep the freshest files.
    files.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| b.0.cmp(&a.0)));
    let mut kept_bytes: u64 = 0;
    let mut removed = 0usize;
    for (idx, (path, _, len)) in files.into_iter().enumerate() {
        let over_count = idx >= keep_files;
        let over_budget = idx > 0 && kept_bytes.saturating_add(len) > max_total_bytes;
        if over_count || over_budget {
            if fs::remove_file(&path).is_ok() {
                removed += 1;
            }
        } else {
            kept_bytes = kept_bytes.saturating_add(len);
        }
    }
    removed
}

struct BoundedDiskLogWriter {
    tx: SyncSender<Vec<u8>>,
    shedding: Arc<AtomicBool>,
    dropped_full: Arc<AtomicU64>,
    dropped_disk: Arc<AtomicU64>,
}

impl BoundedDiskLogWriter {
    fn spawn(log_dir: PathBuf, file_stem: String) -> Self {
        let (tx, rx) = mpsc::sync_channel::<Vec<u8>>(CHANNEL_CAPACITY);
        let initial_shed = should_shed_disk_writes(available_disk_bytes(&log_dir), false);
        let shedding = Arc::new(AtomicBool::new(initial_shed));
        let dropped_full = Arc::new(AtomicU64::new(0));
        let dropped_disk = Arc::new(AtomicU64::new(0));

        let w_shed = shedding.clone();
        let w_full = dropped_full.clone();
        let w_disk = dropped_disk.clone();
        let _ = std::thread::Builder::new()
            .name(format!("kapi-log-{file_stem}"))
            .spawn(move || {
                run_writer_loop(log_dir, file_stem, rx, w_shed, w_full, w_disk);
            });

        Self {
            tx,
            shedding,
            dropped_full,
            dropped_disk,
        }
    }
}

impl LogWriter for BoundedDiskLogWriter {
    fn write(&self, now: &mut DeferredNow, record: &Record) -> io::Result<()> {
        if self.shedding.load(Ordering::Relaxed) {
            self.dropped_disk.fetch_add(1, Ordering::Relaxed);
            return Ok(());
        }
        let mut buf = Vec::with_capacity(256);
        let _ = opt_format(&mut buf, now, record);
        if buf.len() > MAX_LINE_BYTES {
            buf.truncate(MAX_LINE_BYTES);
        }
        buf.push(b'\n');
        if let Err(TrySendError::Full(_)) = self.tx.try_send(buf) {
            self.dropped_full.fetch_add(1, Ordering::Relaxed);
        }
        Ok(())
    }

    fn flush(&self) -> io::Result<()> {
        Ok(())
    }
}

struct ActiveLogFile {
    file: File,
    size: u64,
    #[cfg(unix)]
    dev: u64,
    #[cfg(unix)]
    ino: u64,
}

#[cfg(unix)]
fn is_open_log_inode_stale(active_path: &Path, open_dev: u64, open_ino: u64) -> bool {
    use std::os::unix::fs::MetadataExt;
    match fs::metadata(active_path) {
        Ok(meta) => (meta.dev(), meta.ino()) != (open_dev, open_ino),
        Err(err) => err.kind() == io::ErrorKind::NotFound,
    }
}

fn open_active_log_file(log_dir: &Path, active_path: &Path) -> io::Result<ActiveLogFile> {
    #[cfg(unix)]
    use std::os::unix::fs::MetadataExt;
    fs::create_dir_all(log_dir)?;
    let file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(active_path)?;
    let meta = file.metadata()?;
    Ok(ActiveLogFile {
        file,
        size: meta.len(),
        #[cfg(unix)]
        dev: meta.dev(),
        #[cfg(unix)]
        ino: meta.ino(),
    })
}

fn rotate_active_log_file(log_dir: &Path, active_path: &Path, stem: &str) {
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let rotated = log_dir.join(format!("{stem}_r{ts}.log"));
    let _ = fs::rename(active_path, rotated);
}

fn run_writer_loop(
    log_dir: PathBuf,
    file_stem: String,
    rx: mpsc::Receiver<Vec<u8>>,
    shedding: Arc<AtomicBool>,
    dropped_full: Arc<AtomicU64>,
    dropped_disk: Arc<AtomicU64>,
) {
    let active_file_name = format!("{file_stem}_rCURRENT.log");
    let active_path = log_dir.join(&active_file_name);
    let mut active_file: Option<ActiveLogFile> = None;
    #[cfg(unix)]
    let mut last_inode_check: Option<Instant> = None;
    let mut last_probe: Option<Instant> = None;
    let mut last_trim: Option<Instant> = None;
    let mut low_disk_mode = false;

    loop {
        let now = Instant::now();
        if last_probe.map_or(true, |t| now.duration_since(t) >= DISK_PROBE_INTERVAL) {
            last_probe = Some(now);
            let free = available_disk_bytes(&log_dir);
            low_disk_mode = free.is_some_and(|b| b < LOW_DISK_TRIM_BYTES);
            let was_shedding = shedding.load(Ordering::Relaxed);
            let next_shed = should_shed_disk_writes(free, was_shedding);
            if next_shed != was_shedding {
                shedding.store(next_shed, Ordering::Relaxed);
                if next_shed {
                    active_file = None;
                }
            }
            if low_disk_mode
                && last_trim.map_or(true, |t| now.duration_since(t) >= LOW_DISK_TRIM_INTERVAL)
            {
                last_trim = Some(now);
                let _ = prune_old_logs_in_dir(
                    &log_dir,
                    LOW_DISK_KEEP_FILES,
                    LOW_DISK_MAX_TOTAL_BYTES,
                    Some(&active_file_name),
                );
                #[cfg(target_os = "macos")]
                crate::platform::macos::cleanup_stale_config_temp_files_default();
            }
        }

        let received = rx.recv_timeout(DISK_PROBE_INTERVAL);
        #[cfg(unix)]
        if let Some(open) = &active_file {
            if last_inode_check.map_or(true, |t| t.elapsed() >= Duration::from_secs(1)) {
                last_inode_check = Some(Instant::now());
                if is_open_log_inode_stale(&active_path, open.dev, open.ino) {
                    active_file = None;
                }
            }
        }
        let line = match received {
            Ok(line) => line,
            Err(RecvTimeoutError::Timeout) => {
                if let Some(open) = active_file.as_mut() {
                    if let Err(err) = open.file.flush() {
                        if is_disk_shed_io_error(&err) {
                            shedding.store(true, Ordering::Relaxed);
                            active_file = None;
                        }
                    }
                }
                continue;
            }
            Err(RecvTimeoutError::Disconnected) => break,
        };

        if shedding.load(Ordering::Relaxed) {
            dropped_disk.fetch_add(1, Ordering::Relaxed);
            active_file = None;
            continue;
        }

        if active_file.is_none() {
            match open_active_log_file(&log_dir, &active_path) {
                Ok(open) => {
                    active_file = Some(open);
                    let (keep, max_bytes) = if low_disk_mode {
                        (LOW_DISK_KEEP_FILES, LOW_DISK_MAX_TOTAL_BYTES)
                    } else {
                        (NORMAL_KEEP_FILES, NORMAL_MAX_TOTAL_BYTES)
                    };
                    let _ = prune_old_logs_in_dir(&log_dir, keep, max_bytes, Some(&active_file_name));
                }
                Err(err) => {
                    if is_disk_shed_io_error(&err) {
                        shedding.store(true, Ordering::Relaxed);
                    }
                    dropped_disk.fetch_add(1, Ordering::Relaxed);
                    continue;
                }
            }
        }

        let full_dropped = dropped_full.swap(0, Ordering::Relaxed);
        let disk_dropped = dropped_disk.swap(0, Ordering::Relaxed);

        let write_result: io::Result<()> = (|| {
            let Some(ActiveLogFile { file, size, .. }) = active_file.as_mut() else {
                return Err(io::Error::other("active log not open"));
            };
            if full_dropped > 0 || disk_dropped > 0 {
                let notice = format!(
                    "[kapi-disk-log] resumed after shedding (dropped_disk={disk_dropped}, dropped_full={full_dropped})\n"
                );
                file.write_all(notice.as_bytes())?;
                *size = size.saturating_add(notice.len() as u64);
            }
            file.write_all(&line)?;
            *size = size.saturating_add(line.len() as u64);
            Ok(())
        })();

        if let Err(err) = write_result {
            if is_disk_shed_io_error(&err) {
                shedding.store(true, Ordering::Relaxed);
            }
            active_file = None;
            dropped_disk.fetch_add(1, Ordering::Relaxed);
            continue;
        }

        let needs_rotate = active_file
            .as_ref()
            .is_some_and(|open| open.size >= ROTATE_FILE_BYTES);
        if needs_rotate {
            active_file = None;
            rotate_active_log_file(&log_dir, &active_path, &file_stem);
            let (keep, max_bytes) = if low_disk_mode {
                (LOW_DISK_KEEP_FILES, LOW_DISK_MAX_TOTAL_BYTES)
            } else {
                (NORMAL_KEEP_FILES, NORMAL_MAX_TOTAL_BYTES)
            };
            let _ = prune_old_logs_in_dir(&log_dir, keep, max_bytes, Some(&active_file_name));
        }
    }
}

/// Initializes a process-lifetime bounded, non-blocking, ENOSPC-safe logger in
/// release builds (in debug builds falls back to `hbb_common::init_log`).
/// Idempotent across `core_main`, `flutter_ffi`, and multi-window sub-engines:
/// subsequent calls return immediately without spawning duplicate writer threads.
pub fn init_bounded_disk_log(log_name: &str) {
    if DISK_LOGGER_INIT_STARTED.swap(true, Ordering::AcqRel) {
        return;
    }
    #[cfg(debug_assertions)]
    {
        let _ = hbb_common::init_log(false, log_name);
    }
    #[cfg(not(debug_assertions))]
    {
        let mut dir = Config::log_path();
        let stem = if log_name.is_empty() {
            "rustdesk".to_owned()
        } else {
            dir.push(log_name);
            log_name.to_owned()
        };
        let writer = BoundedDiskLogWriter::spawn(dir, stem);
        if let Ok(logger) = Logger::try_with_env_or_str(DEFAULT_LOG_SPEC) {
            if let Ok(handle) = logger.log_to_writer(Box::new(writer)).start() {
                let slot = DISK_LOGGER_HANDLE.get_or_init(|| Mutex::new(None));
                if let Ok(mut guard) = slot.lock() {
                    *guard = Some(handle);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn open_inode_detects_unlink_and_external_rotation() {
        let dir = std::env::temp_dir().join(format!("kapi-inode-{}", uuid::Uuid::new_v4()));
        let path = dir.join("server.log");
        let open = open_active_log_file(&dir, &path).unwrap();
        assert!(!is_open_log_inode_stale(&path, open.dev, open.ino));
        fs::remove_file(&path).unwrap();
        assert!(is_open_log_inode_stale(&path, open.dev, open.ino));
        let open = open_active_log_file(&dir, &path).unwrap();
        fs::rename(&path, dir.join("previous.log")).unwrap();
        fs::write(&path, b"replacement").unwrap();
        assert!(is_open_log_inode_stale(&path, open.dev, open.ino));
        fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn writer_reopens_current_log_after_external_removal() {
        for rotate in [false, true] {
            let dir = std::env::temp_dir().join(format!("kapi-writer-{}", uuid::Uuid::new_v4()));
            let path = dir.join("server_rCURRENT.log");
            let (tx, rx) = mpsc::sync_channel(0);
            let log_dir = dir.clone();
            let worker = std::thread::spawn(move || {
                run_writer_loop(
                    log_dir,
                    "server".into(),
                    rx,
                    Default::default(),
                    Default::default(),
                    Default::default(),
                );
            });
            tx.send(b"first".to_vec()).unwrap();
            let deadline = Instant::now() + Duration::from_secs(5);
            while fs::read(&path).ok().as_deref() != Some(b"first") {
                assert!(
                    Instant::now() < deadline,
                    "writer failed to emit first line"
                );
                std::thread::yield_now();
            }
            if rotate {
                fs::rename(&path, dir.join("previous.log")).unwrap();
                fs::write(&path, b"").unwrap();
            } else {
                fs::remove_file(&path).unwrap();
            }
            tx.send(b"second".to_vec()).unwrap();
            drop(tx);
            worker.join().unwrap();
            assert_eq!(fs::read(&path).unwrap(), b"second");
            if rotate {
                assert_eq!(fs::read(dir.join("previous.log")).unwrap(), b"first");
            }
            fs::remove_dir_all(dir).unwrap();
        }
    }

    #[test]
    fn hysteresis_sheds_below_100mib_and_recovers_above_200mib() {
        assert!(should_shed_disk_writes(Some(0), false));
        assert!(should_shed_disk_writes(Some(50 * 1024 * 1024), false));
        // Inside hysteresis band [100 MiB, 200 MiB): preserve previous state.
        assert!(should_shed_disk_writes(Some(150 * 1024 * 1024), true));
        assert!(!should_shed_disk_writes(Some(150 * 1024 * 1024), false));
        // Above recovery threshold: resume logging.
        assert!(!should_shed_disk_writes(Some(250 * 1024 * 1024), true));
        // Unknown disk space preserves current state.
        assert!(should_shed_disk_writes(None, true));
        assert!(!should_shed_disk_writes(None, false));
    }

    #[test]
    fn prune_old_logs_enforces_count_and_byte_budget() {
        let dir = std::env::temp_dir().join(format!(
            "kapi-disk-log-prune-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let mut paths = Vec::new();
        for i in 0..5 {
            let p = dir.join(format!("server_r{i}.log"));
            fs::write(&p, vec![b'a'; 1024]).unwrap();
            // Sleep slightly or rely on reverse lexicographic tie-breaker.
            paths.push(p);
        }
        let unrelated = dir.join("keep.txt");
        fs::write(&unrelated, b"keep").unwrap();

        let removed = prune_old_logs_in_dir(&dir, 2, 1500, Some("server_r0.log"));
        // server_r0.log is excluded (active file); remaining 4 rotated files have budget 1500 -> 1 kept, 3 removed.
        assert_eq!(removed, 3);
        assert!(unrelated.exists());
        assert!(dir.join("server_r0.log").exists());
        let remaining_logs = fs::read_dir(&dir)
            .unwrap()
            .flatten()
            .filter(|e| e.path().extension().and_then(|s| s.to_str()) == Some("log"))
            .count();
        assert_eq!(remaining_logs, 2);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn disk_shed_io_error_recognizes_enospc_and_erofs() {
        assert!(is_disk_shed_io_error(&io::Error::from(
            io::ErrorKind::PermissionDenied
        )));
        #[cfg(unix)]
        {
            assert!(is_disk_shed_io_error(&io::Error::from_raw_os_error(
                hbb_common::libc::ENOSPC
            )));
            assert!(is_disk_shed_io_error(&io::Error::from_raw_os_error(
                hbb_common::libc::EROFS
            )));
            assert!(!is_disk_shed_io_error(&io::Error::from_raw_os_error(
                hbb_common::libc::EADDRINUSE
            )));
        }
    }

    #[test]
    fn available_disk_bytes_probes_nonexistent_child_and_existing_regular_file() {
        let missing_child = std::env::temp_dir().join("kapi-nonexistent-subdir-probe-test");
        let free_missing = available_disk_bytes(&missing_child);
        #[cfg(any(unix, windows))]
        assert!(free_missing.is_some());

        let reg_file = std::env::temp_dir().join(format!(
            "kapi-disk-probe-regular-file-{}.toml",
            std::process::id()
        ));
        fs::write(&reg_file, b"id = '123'\n").unwrap();
        let free_file = available_disk_bytes(&reg_file);
        let _ = fs::remove_file(&reg_file);
        #[cfg(any(unix, windows))]
        assert!(free_file.is_some());
    }
}

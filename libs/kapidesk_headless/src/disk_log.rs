//! Bounded, non-blocking, ENOSPC-shedding logger + stale confy temp cleanup
//! for pure headless KapiDesk daemons.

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

const DEFAULT_LOG_SPEC: &str = "info,reqwest=warn,hyper_util=warn,rustls=warn,webrtc-sctp=warn,webrtc=warn,webrtc_ice::agent::agent_internal=error,webrtc::peer_connection=error";

static DISK_LOGGER_HANDLE: OnceLock<Mutex<Option<LoggerHandle>>> = OnceLock::new();
static GLOBAL_DISK_SHEDDING: AtomicBool = AtomicBool::new(false);

/// Lock-free indicator of whether the host volume is currently in low-disk /
/// ENOSPC shedding mode (< 100 MiB free or a disk write error occurred).
/// Used by heartbeat/control-plane/handoff paths to skip non-essential disk I/O.
pub fn is_disk_shedding() -> bool {
    GLOBAL_DISK_SHEDDING.load(Ordering::Relaxed)
}

#[cfg(test)]
pub fn set_disk_shedding_for_test(v: bool) {
    GLOBAL_DISK_SHEDDING.store(v, Ordering::Relaxed);
}

pub fn should_shed_disk_writes(free_bytes: Option<u64>, currently_shedding: bool) -> bool {
    match free_bytes {
        Some(free) if free < LOW_DISK_SHED_BYTES => true,
        Some(free) if free >= LOW_DISK_RECOVER_BYTES => false,
        _ => currently_shedding,
    }
}

/// Returns `true` for genuine host volume errors (full disk / read-only FS /
/// quota / I/O error) that affect the entire process, excluding local
/// log-directory permission errors (`EACCES`/`EPERM`).
pub fn is_global_volume_shed_io_error(err: &io::Error) -> bool {
    if let Some(code) = err.raw_os_error() {
        #[cfg(unix)]
        {
            return matches!(
                code,
                libc::ENOSPC | libc::EROFS | libc::EIO | libc::EDQUOT
            );
        }
    }
    false
}

pub fn is_disk_shed_io_error(err: &io::Error) -> bool {
    if is_global_volume_shed_io_error(err) || err.kind() == io::ErrorKind::PermissionDenied {
        return true;
    }
    if let Some(code) = err.raw_os_error() {
        #[cfg(unix)]
        {
            return matches!(code, libc::EACCES | libc::EPERM);
        }
    }
    false
}

pub fn available_disk_bytes(path: &Path) -> Option<u64> {
    #[cfg(unix)]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let mut probe = path;
        while !probe.exists() {
            match probe.parent() {
                Some(p) if !p.as_os_str().is_empty() => probe = p,
                _ => break,
            }
        }
        let c_path = CString::new(probe.as_os_str().as_bytes()).ok()?;
        let mut vfs: libc::statvfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statvfs(c_path.as_ptr(), &mut vfs as *mut _) } != 0 {
            return None;
        }
        let frag = if vfs.f_frsize > 0 {
            vfs.f_frsize as u64
        } else {
            vfs.f_bsize as u64
        };
        Some((vfs.f_bavail as u64).saturating_mul(frag))
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        None
    }
}

pub fn prune_old_logs_in_dir(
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

fn is_pid_alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    #[cfg(unix)]
    {
        let Ok(raw_pid) = libc::pid_t::try_from(pid) else {
            return true; // fail closed on out-of-range crafted filenames
        };
        if unsafe { libc::kill(raw_pid, 0) } == 0 {
            return true;
        }
        io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
    }
    #[cfg(not(unix))]
    {
        let _ = pid;
        false
    }
}

/// Removes orphaned `confy` temporary config files (`<stem>.<pid>_ThreadId(...)_<nanos>`)
/// only when `<pid>` is dead OR the temp file is 0 bytes and at least 30s old,
/// preventing concurrent startups/trims from unlinking live in-flight writes.
pub fn cleanup_stale_config_temp_files(dir: &Path) -> usize {
    let Ok(entries) = fs::read_dir(dir) else {
        return 0;
    };
    let mut removed = 0usize;
    let now = SystemTime::now();
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.file_type().is_file() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let Some(dot_pos) = name.rfind('.') else {
            continue;
        };
        let ext = &name[dot_pos + 1..];
        let Some((pid_str, rest)) = ext.split_once("_ThreadId(") else {
            continue;
        };
        if !rest.contains(')') {
            continue;
        }
        let Ok(owner_pid) = pid_str.parse::<u32>() else {
            continue;
        };
        let is_zero_and_old = meta.len() == 0
            && meta
                .modified()
                .ok()
                .and_then(|m| now.duration_since(m).ok())
                .is_some_and(|age| age >= Duration::from_secs(30));
        if !is_pid_alive(owner_pid) || is_zero_and_old {
            if fs::remove_file(&path).is_ok() {
                removed += 1;
            }
        }
    }
    removed
}

pub fn cleanup_stale_config_temp_files_default() -> usize {
    let Some(dir) = Config::file().parent().map(Path::to_path_buf) else {
        return 0;
    };
    cleanup_stale_config_temp_files(&dir)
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
        GLOBAL_DISK_SHEDDING.store(initial_shed, Ordering::Relaxed);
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
    let file = OpenOptions::new().create(true).append(true).open(active_path)?;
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
                GLOBAL_DISK_SHEDDING.store(next_shed, Ordering::Relaxed);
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
                let _ = cleanup_stale_config_temp_files_default();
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
                            if is_global_volume_shed_io_error(&err) {
                                GLOBAL_DISK_SHEDDING.store(true, Ordering::Relaxed);
                            }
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
                        if is_global_volume_shed_io_error(&err) {
                            GLOBAL_DISK_SHEDDING.store(true, Ordering::Relaxed);
                        }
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
                if is_global_volume_shed_io_error(&err) {
                    GLOBAL_DISK_SHEDDING.store(true, Ordering::Relaxed);
                }
            }
            active_file = None;
            dropped_disk.fetch_add(1, Ordering::Relaxed);
            continue;
        }

        if active_file
            .as_ref()
            .is_some_and(|open| open.size >= ROTATE_FILE_BYTES)
        {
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

pub fn init_bounded_disk_log(log_name: &str) {
    let mut dir = Config::log_path();
    let stem = if log_name.is_empty() {
        "kapidesk".to_owned()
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
    fn cleanup_stale_config_temp_files_preserves_live_pid_and_removes_dead_pid() {
        let dir = std::env::temp_dir().join(format!(
            "kapidesk-disk-log-temp-cleanup-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let live_temp = dir.join(format!("RustDesk2.{}_ThreadId(1)_12345", std::process::id()));
        let dead_temp = dir.join("RustDesk2.999999_ThreadId(2)_67890");
        let real_toml = dir.join("RustDesk2.toml");
        fs::write(&live_temp, b"in-flight").unwrap();
        fs::write(&dead_temp, b"stale").unwrap();
        fs::write(&real_toml, b"real").unwrap();

        let removed = cleanup_stale_config_temp_files(&dir);
        assert_eq!(removed, 1);
        assert!(live_temp.exists(), "must not unlink live in-flight confy temp file");
        assert!(!dead_temp.exists(), "must unlink dead-PID orphaned temp file");
        assert!(real_toml.exists());

        let _ = fs::remove_dir_all(&dir);
    }
}

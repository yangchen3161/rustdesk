use super::paste_task::{FileContentsResponse, PasteTask, SendDataFn};
use crate::{
    platform::unix::{
        filetype::FileDescription, FILECONTENTS_FORMAT_NAME, FILEDESCRIPTORW_FORMAT_NAME,
    },
    send_data, ClipboardFile, CliprdrError, CliprdrServiceContext, ProgressPercent,
};
use hbb_common::{log, ResultType};
use objc2::{
    rc::{autoreleasepool, Id},
    runtime::ProtocolObject,
};
use objc2_app_kit::{NSPasteboard, NSPasteboardItem, NSPasteboardTypeFileURL, NSPasteboardWriting};
use objc2_foundation::{NSArray, NSData, NSString, NSURL};
use std::{
    collections::HashSet,
    ffi::CString,
    fs::DirBuilder,
    io,
    os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt},
    path::{Component, Path, PathBuf},
    sync::{
        atomic::{AtomicI32, AtomicIsize, Ordering},
        mpsc::{channel, Sender},
        Arc, Mutex,
    },
};

pub const RUSTDESK_CLIPBOARD_OWNER_FORMAT: &str = "dyn.com.rustdesk.owner";
pub const LEGACY_TEMP_FILE_PREFIX: &str = ".rustdesk_";
pub const CLIPBOARD_CACHE_DIR_NAME: &str = "rustdesk-clipboard-files";
pub const MAX_CLIPBOARD_CACHE_BYTES: u64 = 100 * 1024 * 1024;
pub const MAX_CLIPBOARD_CACHE_FILES: usize = 500;
pub const MIN_FREE_DISK_HEADROOM_BYTES: u64 = 256 * 1024 * 1024;

const OWNER_MARKER_BYTES: &[u8] = &[0b11];

static LAST_SELF_WRITTEN_CHANGE_COUNT: AtomicIsize = AtomicIsize::new(isize::MIN);
static ACTIVE_CONN_ID: AtomicI32 = AtomicI32::new(0);

#[derive(Debug, Clone, Copy)]
struct CacheLimits {
    max_bytes: u64,
    max_files: usize,
    min_free_headroom_bytes: u64,
}

impl Default for CacheLimits {
    fn default() -> Self {
        Self {
            max_bytes: MAX_CLIPBOARD_CACHE_BYTES,
            max_files: MAX_CLIPBOARD_CACHE_FILES,
            min_free_headroom_bytes: MIN_FREE_DISK_HEADROOM_BYTES,
        }
    }
}

struct PasteboardHandle {
    pasteboard: Id<NSPasteboard>,
    is_general: bool,
    release_on_drop: bool,
}

unsafe impl Send for PasteboardHandle {}
unsafe impl Sync for PasteboardHandle {}

impl Drop for PasteboardHandle {
    fn drop(&mut self) {
        if self.release_on_drop {
            autoreleasepool(|_| unsafe {
                let _: () = objc2::msg_send![&*self.pasteboard, releaseGlobally];
            });
        }
    }
}

impl PasteboardHandle {
    fn general() -> ResultType<Arc<Self>> {
        let pasteboard = autoreleasepool(|_| unsafe { NSPasteboard::generalPasteboard() });
        Ok(Arc::new(Self {
            pasteboard,
            is_general: true,
            release_on_drop: false,
        }))
    }

    #[cfg(test)]
    fn unique_for_test() -> Arc<Self> {
        let pasteboard = autoreleasepool(|_| unsafe { NSPasteboard::pasteboardWithUniqueName() });
        Arc::new(Self {
            pasteboard,
            is_general: false,
            release_on_drop: true,
        })
    }

    fn change_count(&self) -> isize {
        autoreleasepool(|_| unsafe { self.pasteboard.changeCount() })
    }

    fn write_file_urls_with_owner(&self, paths: &[PathBuf]) -> Result<isize, CliprdrError> {
        if paths.is_empty() {
            return Err(CliprdrError::InvalidRequest {
                description: "clipboard file list is empty".to_string(),
            });
        }
        autoreleasepool(|_| unsafe {
            let owner_type = NSString::from_str(RUSTDESK_CLIPBOARD_OWNER_FORMAT);
            let owner_data = NSData::with_bytes(OWNER_MARKER_BYTES);
            let mut items: Vec<Id<ProtocolObject<dyn NSPasteboardWriting>>> =
                Vec::with_capacity(paths.len());

            for (idx, path) in paths.iter().enumerate() {
                let meta =
                    std::fs::symlink_metadata(path).map_err(|err| CliprdrError::FileError {
                        path: path.to_string_lossy().to_string(),
                        err,
                    })?;
                if meta.file_type().is_symlink() {
                    return Err(CliprdrError::InvalidRequest {
                        description: format!(
                            "refusing to publish symlink to pasteboard: {}",
                            path.display()
                        ),
                    });
                }
                let path_str = path.to_str().ok_or_else(|| CliprdrError::InvalidRequest {
                    description: "clipboard cache path is not valid UTF-8".to_string(),
                })?;
                let url = NSURL::fileURLWithPath_isDirectory(
                    &NSString::from_str(path_str),
                    meta.is_dir(),
                );
                let Some(url_str) = url.absoluteString() else {
                    return Err(CliprdrError::CommonError {
                        description: format!("failed to build file URL for {}", path.display()),
                    });
                };
                let item = NSPasteboardItem::new();
                if !item.setString_forType(&url_str, NSPasteboardTypeFileURL) {
                    return Err(CliprdrError::CommonError {
                        description: format!(
                            "failed to set file URL pasteboard item for {}",
                            path.display()
                        ),
                    });
                }
                if idx == 0 && !item.setData_forType(&owner_data, &owner_type) {
                    return Err(CliprdrError::CommonError {
                        description: "failed to set owner marker on file pasteboard item"
                            .to_string(),
                    });
                }
                items.push(ProtocolObject::from_id(item));
            }

            self.pasteboard.clearContents();
            let array = NSArray::from_vec(items);
            if !self.pasteboard.writeObjects(&array) {
                return Err(CliprdrError::CommonError {
                    description: "failed to write cached files to pasteboard".to_string(),
                });
            }
            Ok(self.pasteboard.changeCount())
        })
    }

    fn clear_with_owner_marker(&self) -> Result<isize, CliprdrError> {
        autoreleasepool(|_| unsafe {
            let owner_type = NSString::from_str(RUSTDESK_CLIPBOARD_OWNER_FORMAT);
            let owner_data = NSData::with_bytes(OWNER_MARKER_BYTES);
            let item = NSPasteboardItem::new();
            let _ = item.setData_forType(&owner_data, &owner_type);
            let items: Vec<Id<ProtocolObject<dyn NSPasteboardWriting>>> =
                vec![ProtocolObject::from_id(item)];
            self.pasteboard.clearContents();
            let array = NSArray::from_vec(items);
            if !self.pasteboard.writeObjects(&array) {
                return Err(CliprdrError::CommonError {
                    description: "failed to clear pasteboard with owner marker".to_string(),
                });
            }
            Ok(self.pasteboard.changeCount())
        })
    }
}

#[derive(Debug, Clone)]
struct PendingRequest {
    generation: u64,
    conn_id: i32,
    baseline_change_count: isize,
}

#[derive(Debug, Clone)]
struct DownloadingBatch {
    generation: u64,
    conn_id: i32,
    batch_dir: PathBuf,
}

#[derive(Debug, Clone)]
struct PublishedBatch {
    conn_id: i32,
    batch_dir: PathBuf,
    written_change_count: isize,
}

#[derive(Default)]
struct SessionState {
    generation: u64,
    pending: Option<PendingRequest>,
    downloading: Option<DownloadingBatch>,
    published: Option<PublishedBatch>,
}

pub struct PasteboardContext {
    pasteboard: Arc<PasteboardHandle>,
    cache_root: PathBuf,
    limits: CacheLimits,
    send_fn: SendDataFn,
    state: Arc<Mutex<SessionState>>,
    tx_paste_task: Sender<FileContentsResponse>,
    paste_task: Arc<Mutex<PasteTask>>,
}

unsafe impl Send for PasteboardContext {}
unsafe impl Sync for PasteboardContext {}

impl Drop for PasteboardContext {
    fn drop(&mut self) {
        self.paste_task.lock().unwrap().cancel();
        let dirs_to_remove = {
            let mut state = self.state.lock().unwrap();
            state.generation = state.generation.wrapping_add(1);
            state.pending = None;
            let mut dirs = Vec::new();
            if let Some(downloading) = state.downloading.take() {
                dirs.push(downloading.batch_dir);
            }
            if let Some(published) = state.published.take() {
                if self.pasteboard.change_count() != published.written_change_count {
                    dirs.push(published.batch_dir);
                }
            }
            dirs
        };
        for dir in dirs_to_remove {
            remove_batch_dir(&dir);
        }
    }
}

impl CliprdrServiceContext for PasteboardContext {
    fn set_is_stopped(&mut self) -> Result<(), CliprdrError> {
        Ok(())
    }

    fn empty_clipboard(&mut self, conn_id: i32) -> Result<bool, CliprdrError> {
        Ok(self.empty_clipboard_(conn_id))
    }

    fn server_clip_file(&mut self, conn_id: i32, msg: ClipboardFile) -> Result<(), CliprdrError> {
        self.server_clip_file_(conn_id, msg)
    }

    fn get_progress_percent(&self) -> Option<ProgressPercent> {
        self.paste_task.lock().unwrap().progress_percent()
    }

    fn cancel(&mut self) {
        self.paste_task.lock().unwrap().cancel();
    }
}

pub fn clipboard_cache_root() -> PathBuf {
    dirs::cache_dir()
        .unwrap_or_else(std::env::temp_dir)
        .join(CLIPBOARD_CACHE_DIR_NAME)
}

pub fn is_current_change_count_owned() -> bool {
    let last_written = LAST_SELF_WRITTEN_CHANGE_COUNT.load(Ordering::SeqCst);
    if last_written == isize::MIN {
        return false;
    }
    let current = autoreleasepool(|_| unsafe { NSPasteboard::generalPasteboard().changeCount() });
    current == last_written
}

pub fn is_active_conn(conn_id: i32) -> bool {
    conn_id != 0 && ACTIVE_CONN_ID.load(Ordering::SeqCst) == conn_id
}

pub fn is_managed_clipboard_path(url_or_path: &str) -> bool {
    is_managed_clipboard_path_with_root(url_or_path, &clipboard_cache_root())
}

fn is_managed_clipboard_path_with_root(url_or_path: &str, cache_root: &Path) -> bool {
    let Some(candidate) = normalize_local_path(url_or_path) else {
        return false;
    };

    if is_legacy_placeholder_path(&candidate) {
        return true;
    }

    if let Some(root_str) = cache_root.to_str() {
        if let Some(norm_root) = normalize_local_path(root_str) {
            if is_path_within_dir(&candidate, &norm_root) {
                return true;
            }
        }
    }
    if let Ok(canon_root) = std::fs::canonicalize(cache_root) {
        if let Some(root_str) = canon_root.to_str() {
            if let Some(norm_root) = normalize_local_path(root_str) {
                if is_path_within_dir(&candidate, &norm_root) {
                    return true;
                }
            }
        }
    }
    false
}

fn is_path_within_dir(candidate: &str, normalized_root: &str) -> bool {
    if candidate == normalized_root {
        return true;
    }
    candidate
        .strip_prefix(normalized_root)
        .map(|rest| rest.starts_with('/'))
        .unwrap_or(false)
}

fn is_legacy_placeholder_path(normalized_path: &str) -> bool {
    let Some(rest) = normalized_path.strip_prefix("/tmp/") else {
        return false;
    };
    let Some(uuid_str) = rest.strip_prefix(LEGACY_TEMP_FILE_PREFIX) else {
        return false;
    };
    uuid_str.parse::<uuid::Uuid>().is_ok()
}

fn normalize_local_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let without_scheme = if let Some(rest) = trimmed.strip_prefix("file://localhost/") {
        format!("/{}", percent_decode_utf8(rest))
    } else if let Some(rest) = trimmed.strip_prefix("file://") {
        percent_decode_utf8(rest)
    } else {
        trimmed.to_string()
    };

    if !without_scheme.starts_with('/') {
        return None;
    }

    // Collapse duplicate leading slashes (e.g. legacy `//tmp/.rustdesk_<uuid>`).
    let collapsed = format!("/{}", without_scheme.trim_start_matches('/'));
    let trimmed_slash = if collapsed.len() > 1 {
        collapsed.trim_end_matches('/').to_string()
    } else {
        collapsed
    };

    let canonical_prefix = if let Some(rest) = trimmed_slash.strip_prefix("/private/tmp") {
        if rest.is_empty() || rest.starts_with('/') {
            format!("/tmp{}", rest)
        } else {
            trimmed_slash
        }
    } else if let Some(rest) = trimmed_slash.strip_prefix("/private/var") {
        if rest.is_empty() || rest.starts_with('/') {
            format!("/var{}", rest)
        } else {
            trimmed_slash
        }
    } else {
        trimmed_slash
    };

    Some(canonical_prefix)
}

fn percent_decode_utf8(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn ensure_private_dir(dir: &Path) -> io::Result<()> {
    match std::fs::symlink_metadata(dir) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    format!("clipboard cache path is not a regular directory: {}", dir.display()),
                ));
            }
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
        }
        Err(err) => return Err(err),
    }
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    Ok(())
}

fn available_disk_space(path: &Path) -> Option<u64> {
    let c_path = CString::new(path.to_str()?).ok()?;
    let mut stat: libc::statvfs = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::statvfs(c_path.as_ptr(), &mut stat) };
    if rc != 0 {
        return None;
    }
    let block_size = if stat.f_frsize > 0 {
        stat.f_frsize as u64
    } else {
        stat.f_bsize as u64
    };
    Some((stat.f_bavail as u64).saturating_mul(block_size))
}

fn remove_batch_dir(path: &Path) {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.is_dir() && !meta.file_type().is_symlink() => {
            if let Err(err) = std::fs::remove_dir_all(path) {
                log::warn!(
                    "failed to remove macOS clipboard cache dir {}: {}",
                    path.display(),
                    err
                );
            }
        }
        _ => {}
    }
}

fn cleanup_stale_cache_batches(cache_root: &Path, keep: Option<&Path>) {
    let Ok(entries) = std::fs::read_dir(cache_root) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if keep.map(|k| k == path).unwrap_or(false) {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if name.parse::<uuid::Uuid>().is_ok() {
            remove_batch_dir(&path);
        }
    }
}

fn cleanup_legacy_tmp_placeholders() {
    let current_uid = unsafe { libc::geteuid() };
    let Ok(entries) = std::fs::read_dir("/tmp") else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let Some(uuid_str) = name.strip_prefix(LEGACY_TEMP_FILE_PREFIX) else {
            continue;
        };
        if uuid_str.parse::<uuid::Uuid>().is_err() {
            continue;
        }
        if let Ok(meta) = std::fs::symlink_metadata(&path) {
            if meta.is_file() && !meta.file_type().is_symlink() && meta.uid() == current_uid {
                let _ = std::fs::remove_file(&path);
            }
        }
    }
}

fn collect_top_level_paths(
    batch_dir: &Path,
    files: &[FileDescription],
) -> Result<Vec<PathBuf>, CliprdrError> {
    let mut seen = HashSet::new();
    let mut top_level = Vec::new();
    for file in files {
        let mut components = file.name.components();
        let Some(Component::Normal(first)) = components.next() else {
            return Err(CliprdrError::InvalidRequest {
                description: format!(
                    "clipboard file path missing top-level component: {}",
                    file.name.display()
                ),
            });
        };
        if seen.insert(first.to_os_string()) {
            top_level.push(batch_dir.join(first));
        }
    }
    Ok(top_level)
}

fn checked_total_size(files: &[FileDescription]) -> Option<u64> {
    files
        .iter()
        .filter(|file| file.kind == crate::platform::unix::FileType::File)
        .try_fold(0u64, |acc, file| acc.checked_add(file.size))
}

impl PasteboardContext {
    fn new_internal(
        pasteboard: Arc<PasteboardHandle>,
        cache_root: PathBuf,
        limits: CacheLimits,
        send_fn: SendDataFn,
    ) -> Self {
        let (tx_paste_task, rx_paste_task) = channel();
        let paste_task = PasteTask::new_with_sender(rx_paste_task, send_fn.clone());
        Self {
            pasteboard,
            cache_root,
            limits,
            send_fn,
            state: Arc::new(Mutex::new(SessionState::default())),
            tx_paste_task,
            paste_task: Arc::new(Mutex::new(paste_task)),
        }
    }

    fn empty_clipboard_(&mut self, conn_id: i32) -> bool {
        let should_cancel = {
            let state = self.state.lock().unwrap();
            conn_id == 0
                || state
                    .downloading
                    .as_ref()
                    .map(|d| d.conn_id == conn_id)
                    .unwrap_or(false)
        };
        if should_cancel {
            self.paste_task.lock().unwrap().cancel();
        }

        let (dirs_to_remove, should_clear_pasteboard) = {
            let mut state = self.state.lock().unwrap();
            let mut dirs = Vec::new();
            let mut touched = false;

            if state
                .pending
                .as_ref()
                .map(|p| conn_id == 0 || p.conn_id == conn_id)
                .unwrap_or(false)
            {
                state.pending = None;
                touched = true;
            }
            if state
                .downloading
                .as_ref()
                .map(|d| conn_id == 0 || d.conn_id == conn_id)
                .unwrap_or(false)
            {
                if let Some(downloading) = state.downloading.take() {
                    dirs.push(downloading.batch_dir);
                }
                touched = true;
            }
            let mut clear_pb = false;
            if state
                .published
                .as_ref()
                .map(|p| conn_id == 0 || p.conn_id == conn_id)
                .unwrap_or(false)
            {
                if let Some(published) = state.published.take() {
                    if self.pasteboard.change_count() == published.written_change_count {
                        clear_pb = true;
                    }
                    dirs.push(published.batch_dir);
                }
                touched = true;
            }
            if touched {
                state.generation = state.generation.wrapping_add(1);
            }
            (dirs, clear_pb)
        };

        if should_clear_pasteboard {
            match self.pasteboard.clear_with_owner_marker() {
                Ok(new_cc) => {
                    if self.pasteboard.is_general {
                        LAST_SELF_WRITTEN_CHANGE_COUNT.store(new_cc, Ordering::SeqCst);
                    }
                }
                Err(err) => {
                    log::debug!("failed to clear macOS file pasteboard: {}", err);
                }
            }
        }
        if self.pasteboard.is_general
            && (conn_id == 0 || ACTIVE_CONN_ID.load(Ordering::SeqCst) == conn_id)
        {
            ACTIVE_CONN_ID.store(0, Ordering::SeqCst);
            if !should_clear_pasteboard {
                LAST_SELF_WRITTEN_CHANGE_COUNT.store(isize::MIN, Ordering::SeqCst);
            }
        }

        for dir in dirs_to_remove {
            remove_batch_dir(&dir);
        }
        true
    }

    fn server_clip_file_(&mut self, conn_id: i32, msg: ClipboardFile) -> Result<(), CliprdrError> {
        match msg {
            ClipboardFile::FormatList { format_list } => {
                self.handle_format_list(conn_id, format_list)?;
            }
            ClipboardFile::FormatDataResponse {
                msg_flags,
                format_data,
            } => {
                self.handle_format_data_response(conn_id, msg_flags, format_data)?;
            }
            ClipboardFile::FileContentsResponse {
                msg_flags,
                stream_id,
                requested_data,
            } => {
                self.handle_file_contents_response(conn_id, msg_flags, stream_id, requested_data)?;
            }
            ClipboardFile::TryEmpty => {
                self.handle_try_empty(conn_id);
            }
            _ => {}
        }
        Ok(())
    }

    fn handle_format_list(
        &self,
        conn_id: i32,
        format_list: Vec<(i32, String)>,
    ) -> Result<(), CliprdrError> {
        if !format_list
            .iter()
            .any(|(_, name)| name == FILECONTENTS_FORMAT_NAME)
        {
            return Err(CliprdrError::CommonError {
                description: "no file contents format found".to_string(),
            });
        }
        let Some(file_descriptor_id) = format_list
            .iter()
            .find(|(_, name)| name == FILEDESCRIPTORW_FORMAT_NAME)
            .map(|(id, _)| *id)
        else {
            return Err(CliprdrError::CommonError {
                description: "no file descriptor format found".to_string(),
            });
        };

        // Preempt any in-flight download from a previous copy so newer remote copies never get blocked.
        self.paste_task.lock().unwrap().cancel();

        let baseline_change_count = self.pasteboard.change_count();
        let (generation, old_downloading_dir) = {
            let mut state = self.state.lock().unwrap();
            state.generation = state.generation.wrapping_add(1);
            let generation = state.generation;
            let old_dir = state.downloading.take().map(|d| d.batch_dir);
            state.pending = Some(PendingRequest {
                generation,
                conn_id,
                baseline_change_count,
            });
            (generation, old_dir)
        };
        if let Some(dir) = old_downloading_dir {
            remove_batch_dir(&dir);
        }

        let req = ClipboardFile::FormatDataRequest {
            requested_format_id: file_descriptor_id,
        };
        if let Err(err) = (self.send_fn)(conn_id, req) {
            let mut state = self.state.lock().unwrap();
            if state
                .pending
                .as_ref()
                .map(|p| p.generation == generation)
                .unwrap_or(false)
            {
                state.pending = None;
            }
            return Err(err);
        }
        Ok(())
    }

    fn handle_format_data_response(
        &self,
        conn_id: i32,
        msg_flags: i32,
        format_data: Vec<u8>,
    ) -> Result<(), CliprdrError> {
        log::trace!("handle format data response, msg_flags: {msg_flags}");
        let pending = {
            let mut state = self.state.lock().unwrap();
            match state.pending.as_ref() {
                Some(p) if p.conn_id == conn_id && p.generation == state.generation => {
                    state.pending.take()
                }
                _ => None,
            }
        };
        let Some(pending) = pending else {
            log::trace!("ignoring stale clipboard format data response for conn {conn_id}");
            return Ok(());
        };
        if msg_flags != 0x1 || format_data.is_empty() {
            log::trace!(
                "remote reported clipboard format data failure or empty payload: msg_flags={msg_flags}"
            );
            return Ok(());
        }

        if self.pasteboard.change_count() != pending.baseline_change_count {
            log::trace!("skipping remote clipboard file cache: local clipboard already changed");
            return Ok(());
        }

        let files = FileDescription::parse_file_descriptors(format_data, conn_id)?;
        if files.is_empty() {
            return Ok(());
        }

        if files.len() > self.limits.max_files {
            log::info!(
                "skipping macOS clipboard file auto-cache: file_count={} exceeds limit={}; use file transfer",
                files.len(),
                self.limits.max_files
            );
            return Ok(());
        }
        let Some(total_size) = checked_total_size(&files) else {
            log::warn!("skipping macOS clipboard file auto-cache: total file size overflow");
            return Ok(());
        };
        if total_size > self.limits.max_bytes {
            log::info!(
                "skipping macOS clipboard file auto-cache: total_size={} bytes exceeds limit={} bytes; use file transfer",
                total_size,
                self.limits.max_bytes
            );
            return Ok(());
        }

        ensure_private_dir(&self.cache_root).map_err(|err| CliprdrError::FileError {
            path: self.cache_root.to_string_lossy().to_string(),
            err,
        })?;
        if let Some(free_bytes) = available_disk_space(&self.cache_root) {
            let required = total_size.saturating_add(self.limits.min_free_headroom_bytes);
            if free_bytes < required {
                log::warn!(
                    "skipping macOS clipboard file auto-cache: free_bytes={} < required_bytes={}",
                    free_bytes,
                    required
                );
                return Ok(());
            }
        }

        let batch_dir = self.cache_root.join(uuid::Uuid::new_v4().to_string());
        ensure_private_dir(&batch_dir).map_err(|err| CliprdrError::FileError {
            path: batch_dir.to_string_lossy().to_string(),
            err,
        })?;
        let top_level_paths = match collect_top_level_paths(&batch_dir, &files) {
            Ok(paths) => paths,
            Err(err) => {
                remove_batch_dir(&batch_dir);
                return Err(err);
            }
        };

        {
            let mut state = self.state.lock().unwrap();
            if state.generation != pending.generation {
                drop(state);
                remove_batch_dir(&batch_dir);
                return Ok(());
            }
            state.downloading = Some(DownloadingBatch {
                generation: pending.generation,
                conn_id,
                batch_dir: batch_dir.clone(),
            });
        }

        let state_arc = self.state.clone();
        let pasteboard = self.pasteboard.clone();
        let cache_root = self.cache_root.clone();
        let batch_dir_cb = batch_dir.clone();
        let generation = pending.generation;
        let baseline_change_count = pending.baseline_change_count;

        let on_complete = Box::new(move |result: Result<(), CliprdrError>| {
            if let Err(err) = result {
                log::debug!(
                    "macOS clipboard file cache task did not complete for gen {}: {}",
                    generation,
                    err
                );
                let mut state = state_arc.lock().unwrap();
                if state
                    .downloading
                    .as_ref()
                    .map(|d| d.generation == generation)
                    .unwrap_or(false)
                {
                    state.downloading = None;
                }
                drop(state);
                remove_batch_dir(&batch_dir_cb);
                return;
            }

            let (dir_to_remove, keep_dir_for_sweep) = {
                let mut state = state_arc.lock().unwrap();
                let is_current = state.generation == generation
                    && state
                        .downloading
                        .as_ref()
                        .map(|d| d.generation == generation)
                        .unwrap_or(false);
                if !is_current {
                    (Some(batch_dir_cb.clone()), None)
                } else if pasteboard.change_count() != baseline_change_count {
                    log::debug!(
                        "discarding downloaded remote clipboard files because local clipboard changed during transfer"
                    );
                    state.downloading = None;
                    (Some(batch_dir_cb.clone()), None)
                } else {
                    match pasteboard.write_file_urls_with_owner(&top_level_paths) {
                        Ok(new_cc) => {
                            if pasteboard.is_general {
                                LAST_SELF_WRITTEN_CHANGE_COUNT.store(new_cc, Ordering::SeqCst);
                                ACTIVE_CONN_ID.store(conn_id, Ordering::SeqCst);
                            }
                            state.downloading = None;
                            let old_published = state.published.replace(PublishedBatch {
                                conn_id,
                                batch_dir: batch_dir_cb.clone(),
                                written_change_count: new_cc,
                            });
                            (
                                old_published.map(|p| p.batch_dir),
                                Some(batch_dir_cb.clone()),
                            )
                        }
                        Err(err) => {
                            log::error!(
                                "failed to publish cached remote files to macOS pasteboard: {}",
                                err
                            );
                            state.downloading = None;
                            (Some(batch_dir_cb.clone()), None)
                        }
                    }
                }
            };

            if let Some(dir) = dir_to_remove {
                remove_batch_dir(&dir);
            }
            if let Some(keep_dir) = keep_dir_for_sweep {
                cleanup_stale_cache_batches(&cache_root, Some(&keep_dir));
            }
        });

        self.paste_task
            .lock()
            .unwrap()
            .start_with_callback(batch_dir, files, false, Some(on_complete));
        Ok(())
    }

    fn handle_file_contents_response(
        &self,
        conn_id: i32,
        msg_flags: i32,
        stream_id: i32,
        requested_data: Vec<u8>,
    ) -> Result<(), CliprdrError> {
        log::trace!("handle file contents response");
        self.tx_paste_task
            .send(FileContentsResponse {
                conn_id,
                msg_flags,
                stream_id,
                requested_data,
            })
            .ok();
        Ok(())
    }

    fn handle_try_empty(&mut self, conn_id: i32) {
        log::trace!("empty_clipboard called");
        let ret = self.empty_clipboard_(conn_id);
        log::trace!(
            "empty_clipboard called, conn_id {}, return {}",
            conn_id,
            ret
        );
    }
}

#[inline]
pub fn create_pasteboard_context() -> ResultType<Box<PasteboardContext>> {
    let pasteboard = PasteboardHandle::general()?;
    let cache_root = clipboard_cache_root();
    cleanup_legacy_tmp_placeholders();
    cleanup_stale_cache_batches(&cache_root, None);
    let context = PasteboardContext::new_internal(
        pasteboard,
        cache_root,
        CacheLimits::default(),
        Arc::new(send_data),
    );
    Ok(Box::new(context))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::unix::{local_file::construct_file_list, FILEDESCRIPTOR_FORMAT_ID};
    use objc2_app_kit::NSPasteboardTypeString;
    use std::time::{Duration, Instant};

    struct TestDir(PathBuf);

    impl TestDir {
        fn new() -> Self {
            let dir = std::env::temp_dir().join(format!(
                "rustdesk-macos-clip-test-{}",
                uuid::Uuid::new_v4()
            ));
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            std::fs::remove_dir_all(&self.0).ok();
        }
    }

    fn read_pasteboard_file_paths(pb: &PasteboardHandle) -> Vec<PathBuf> {
        autoreleasepool(|_| unsafe {
            let Some(items) = pb.pasteboard.pasteboardItems() else {
                return vec![];
            };
            let mut out = Vec::new();
            for item in items.iter() {
                if let Some(url_str) = item.stringForType(NSPasteboardTypeFileURL) {
                    if let Some(url) = NSURL::URLWithString(&url_str) {
                        if let Some(path) = url.path() {
                            out.push(PathBuf::from(path.to_string()));
                        }
                    }
                }
            }
            out
        })
    }

    fn read_pasteboard_owner_marker(pb: &PasteboardHandle) -> Option<Vec<u8>> {
        autoreleasepool(|_| unsafe {
            let owner_type = NSString::from_str(RUSTDESK_CLIPBOARD_OWNER_FORMAT);
            let items = pb.pasteboard.pasteboardItems()?;
            for item in items.iter() {
                if let Some(data) = item.dataForType(&owner_type) {
                    return Some(data.bytes().to_vec());
                }
            }
            None
        })
    }

    fn write_plain_text_to_pasteboard(pb: &PasteboardHandle, text: &str) {
        autoreleasepool(|_| unsafe {
            let item = NSPasteboardItem::new();
            assert!(item.setString_forType(&NSString::from_str(text), NSPasteboardTypeString));
            pb.pasteboard.clearContents();
            let array = NSArray::from_vec(vec![ProtocolObject::from_id(item)]);
            assert!(pb.pasteboard.writeObjects(&array));
        });
    }

    fn build_descriptor_pdu(src_paths: &[PathBuf]) -> Vec<u8> {
        use hbb_common::bytes::{BufMut, BytesMut};

        let list = construct_file_list(src_paths).unwrap();
        let mut buf = BytesMut::new();
        buf.put_u32_le(list.len() as u32);
        for item in &list {
            buf.put_slice(&item.as_bin().unwrap());
        }
        buf.to_vec()
    }

    fn format_list_msg() -> ClipboardFile {
        ClipboardFile::FormatList {
            format_list: vec![
                (FILEDESCRIPTOR_FORMAT_ID, FILEDESCRIPTORW_FORMAT_NAME.to_string()),
                (49267, FILECONTENTS_FORMAT_NAME.to_string()),
            ],
        }
    }

    fn wait_until(timeout: Duration, mut pred: impl FnMut() -> bool) -> bool {
        let start = Instant::now();
        while start.elapsed() < timeout {
            if pred() {
                return true;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        pred()
    }

    #[test]
    fn caches_real_files_and_folders_with_owner_marker_and_no_placeholder() {
        let src = TestDir::new();
        let cache = TestDir::new();
        let file_a = src.0.join("需求 文档#1.txt");
        let dir_b = src.0.join("project");
        let nested_c = dir_b.join("main.rs");
        let empty_d = src.0.join("empty.txt");
        std::fs::write(&file_a, b"hello kapidesk").unwrap();
        std::fs::create_dir_all(&dir_b).unwrap();
        std::fs::write(&nested_c, b"fn main() {}").unwrap();
        std::fs::write(&empty_d, b"").unwrap();

        let pdu = build_descriptor_pdu(&[file_a.clone(), dir_b.clone(), empty_d.clone()]);
        let files_meta = FileDescription::parse_file_descriptors(pdu.clone(), 7).unwrap();

        let pb = PasteboardHandle::unique_for_test();
        let initial_cc = pb.change_count();
        let (tx_out, rx_out) = channel::<(i32, ClipboardFile)>();
        let send_fn: SendDataFn = Arc::new(move |cid, msg| {
            tx_out.send((cid, msg)).unwrap();
            Ok(())
        });

        let mut ctx = PasteboardContext::new_internal(
            pb.clone(),
            cache.0.clone(),
            CacheLimits::default(),
            send_fn,
        );

        // Step 1: FormatList must immediately send FormatDataRequest WITHOUT touching the pasteboard.
        ctx.server_clip_file(7, format_list_msg()).unwrap();
        assert_eq!(pb.change_count(), initial_cc);
        let (cid, req) = rx_out.recv_timeout(Duration::from_secs(1)).unwrap();
        assert_eq!(cid, 7);
        assert!(matches!(
            req,
            ClipboardFile::FormatDataRequest {
                requested_format_id: FILEDESCRIPTOR_FORMAT_ID
            }
        ));

        // Step 2: FormatDataResponse triggers background download of real files.
        ctx.server_clip_file(
            7,
            ClipboardFile::FormatDataResponse {
                msg_flags: 1,
                format_data: pdu,
            },
        )
        .unwrap();

        // Feed requested file chunks matching the descriptors.
        let mut content_map = std::collections::HashMap::new();
        content_map.insert("需求 文档#1.txt", b"hello kapidesk".as_slice());
        content_map.insert("project/main.rs", b"fn main() {}".as_slice());

        while let Ok((cid, msg)) = rx_out.recv_timeout(Duration::from_millis(500)) {
            assert_eq!(cid, 7);
            if let ClipboardFile::FileContentsRequest {
                stream_id,
                list_index,
                n_position_low,
                cb_requested,
                ..
            } = msg
            {
                let desc = &files_meta[list_index as usize];
                let rel = desc.name.to_string_lossy();
                let data = content_map[rel.as_ref()];
                let start = n_position_low as usize;
                let end = (start + cb_requested as usize).min(data.len());
                ctx.server_clip_file(
                    7,
                    ClipboardFile::FileContentsResponse {
                        msg_flags: 1,
                        stream_id,
                        requested_data: data[start..end].to_vec(),
                    },
                )
                .unwrap();
            }
        }

        // Step 3: Pasteboard now has real file URLs and owner marker, and ZERO `.rustdesk_` placeholders.
        assert!(wait_until(Duration::from_secs(2), || {
            pb.change_count() != initial_cc
        }));

        let paths = read_pasteboard_file_paths(&pb);
        assert_eq!(paths.len(), 3);
        let names: Vec<String> = paths
            .iter()
            .map(|p| p.file_name().unwrap().to_string_lossy().to_string())
            .collect();
        assert_eq!(names, vec!["需求 文档#1.txt", "project", "empty.txt"]);
        assert_eq!(std::fs::read(&paths[0]).unwrap(), b"hello kapidesk");
        assert_eq!(
            std::fs::read(paths[1].join("main.rs")).unwrap(),
            b"fn main() {}"
        );
        assert_eq!(std::fs::read(&paths[2]).unwrap(), b"");
        assert_eq!(
            read_pasteboard_owner_marker(&pb).as_deref(),
            Some(OWNER_MARKER_BYTES)
        );
        for p in &paths {
            assert!(is_managed_clipboard_path_with_root(
                p.to_str().unwrap(),
                &cache.0
            ));
        }

        // Step 4: TryEmpty clears pasteboard and deletes cached batch directory.
        let batch_dir = paths[0].parent().unwrap().to_path_buf();
        assert!(batch_dir.exists());
        ctx.server_clip_file(7, ClipboardFile::TryEmpty).unwrap();
        assert!(read_pasteboard_file_paths(&pb).is_empty());
        assert!(!batch_dir.exists());
    }

    #[test]
    fn skips_oversized_remote_selection_without_polluting_clipboard() {
        let src = TestDir::new();
        let cache = TestDir::new();
        let big = src.0.join("big.bin");
        std::fs::write(&big, vec![42u8; 256]).unwrap();
        let pdu = build_descriptor_pdu(&[big]);

        let pb = PasteboardHandle::unique_for_test();
        write_plain_text_to_pasteboard(&pb, "keep me");
        let initial_cc = pb.change_count();
        let (tx_out, rx_out) = channel::<(i32, ClipboardFile)>();
        let send_fn: SendDataFn = Arc::new(move |cid, msg| {
            tx_out.send((cid, msg)).unwrap();
            Ok(())
        });

        let mut ctx = PasteboardContext::new_internal(
            pb.clone(),
            cache.0.clone(),
            CacheLimits {
                max_bytes: 128,
                max_files: 10,
                min_free_headroom_bytes: 0,
            },
            send_fn,
        );

        ctx.server_clip_file(1, format_list_msg()).unwrap();
        let _ = rx_out.recv_timeout(Duration::from_secs(1)).unwrap();
        ctx.server_clip_file(
            1,
            ClipboardFile::FormatDataResponse {
                msg_flags: 1,
                format_data: pdu,
            },
        )
        .unwrap();

        // No FileContentsRequest sent, pasteboard untouched.
        assert!(rx_out.recv_timeout(Duration::from_millis(100)).is_err());
        assert_eq!(pb.change_count(), initial_cc);
        assert!(read_pasteboard_file_paths(&pb).is_empty());
    }

    #[test]
    fn discards_downloaded_files_if_local_clipboard_changed_mid_transfer() {
        let src = TestDir::new();
        let cache = TestDir::new();
        let file = src.0.join("late.txt");
        std::fs::write(&file, b"remote payload").unwrap();
        let pdu = build_descriptor_pdu(&[file]);

        let pb = PasteboardHandle::unique_for_test();
        write_plain_text_to_pasteboard(&pb, "before");
        let (tx_out, rx_out) = channel::<(i32, ClipboardFile)>();
        let send_fn: SendDataFn = Arc::new(move |cid, msg| {
            tx_out.send((cid, msg)).unwrap();
            Ok(())
        });

        let mut ctx = PasteboardContext::new_internal(
            pb.clone(),
            cache.0.clone(),
            CacheLimits {
                max_bytes: 1024 * 1024,
                max_files: 10,
                min_free_headroom_bytes: 0,
            },
            send_fn,
        );

        ctx.server_clip_file(2, format_list_msg()).unwrap();
        let _ = rx_out.recv_timeout(Duration::from_secs(1)).unwrap();
        ctx.server_clip_file(
            2,
            ClipboardFile::FormatDataResponse {
                msg_flags: 1,
                format_data: pdu,
            },
        )
        .unwrap();

        let (_, req) = rx_out.recv_timeout(Duration::from_secs(1)).unwrap();
        let ClipboardFile::FileContentsRequest { stream_id, .. } = req else {
            panic!("expected FileContentsRequest");
        };

        // User copies local text while download is in flight.
        write_plain_text_to_pasteboard(&pb, "fresh local text");
        let user_cc = pb.change_count();

        // Remote chunk arrives afterwards.
        ctx.server_clip_file(
            2,
            ClipboardFile::FileContentsResponse {
                msg_flags: 1,
                stream_id,
                requested_data: b"remote payload".to_vec(),
            },
        )
        .unwrap();

        assert!(wait_until(Duration::from_secs(2), || {
            ctx.paste_task.lock().unwrap().is_finished()
                && std::fs::read_dir(&cache.0).unwrap().next().is_none()
        }));

        // User's local text must NOT be overwritten and temp cache dir must be cleaned up.
        assert_eq!(pb.change_count(), user_cc);
        assert!(read_pasteboard_file_paths(&pb).is_empty());
    }

    #[test]
    fn newer_format_list_preempts_old_transfer_and_ignores_stale_chunks() {
        let src = TestDir::new();
        let cache = TestDir::new();
        let first = src.0.join("first.txt");
        let second = src.0.join("second.txt");
        std::fs::write(&first, b"FIRST_CONTENT").unwrap();
        std::fs::write(&second, b"SECOND_OK").unwrap();
        let pdu1 = build_descriptor_pdu(&[first]);
        let pdu2 = build_descriptor_pdu(&[second]);

        let pb = PasteboardHandle::unique_for_test();
        let initial_cc = pb.change_count();
        let (tx_out, rx_out) = channel::<(i32, ClipboardFile)>();
        let send_fn: SendDataFn = Arc::new(move |cid, msg| {
            tx_out.send((cid, msg)).unwrap();
            Ok(())
        });

        let mut ctx = PasteboardContext::new_internal(
            pb.clone(),
            cache.0.clone(),
            CacheLimits {
                max_bytes: 1024 * 1024,
                max_files: 10,
                min_free_headroom_bytes: 0,
            },
            send_fn,
        );

        // Start transfer 1 and capture its stream_id.
        ctx.server_clip_file(3, format_list_msg()).unwrap();
        let _ = rx_out.recv_timeout(Duration::from_secs(1)).unwrap();
        ctx.server_clip_file(
            3,
            ClipboardFile::FormatDataResponse {
                msg_flags: 1,
                format_data: pdu1,
            },
        )
        .unwrap();
        let (_, req1) = rx_out.recv_timeout(Duration::from_secs(1)).unwrap();
        let ClipboardFile::FileContentsRequest {
            stream_id: stale_stream_id,
            ..
        } = req1
        else {
            panic!("expected FileContentsRequest for first transfer");
        };

        // Preempt with transfer 2 before transfer 1 completes.
        ctx.server_clip_file(3, format_list_msg()).unwrap();
        let _ = rx_out.recv_timeout(Duration::from_secs(1)).unwrap();
        ctx.server_clip_file(
            3,
            ClipboardFile::FormatDataResponse {
                msg_flags: 1,
                format_data: pdu2,
            },
        )
        .unwrap();
        let (_, req2) = rx_out.recv_timeout(Duration::from_secs(1)).unwrap();
        let ClipboardFile::FileContentsRequest {
            stream_id: fresh_stream_id,
            ..
        } = req2
        else {
            panic!("expected FileContentsRequest for second transfer");
        };
        assert_ne!(stale_stream_id, fresh_stream_id);

        // Deliver a stale chunk from transfer 1 first; it must be ignored.
        ctx.server_clip_file(
            3,
            ClipboardFile::FileContentsResponse {
                msg_flags: 1,
                stream_id: stale_stream_id,
                requested_data: b"FIRST_CON".to_vec(),
            },
        )
        .unwrap();

        // Deliver the valid chunk for transfer 2.
        ctx.server_clip_file(
            3,
            ClipboardFile::FileContentsResponse {
                msg_flags: 1,
                stream_id: fresh_stream_id,
                requested_data: b"SECOND_OK".to_vec(),
            },
        )
        .unwrap();

        assert!(wait_until(Duration::from_secs(2), || {
            pb.change_count() != initial_cc
        }));
        let paths = read_pasteboard_file_paths(&pb);
        assert_eq!(paths.len(), 1);
        assert_eq!(paths[0].file_name().unwrap(), "second.txt");
        assert_eq!(std::fs::read(&paths[0]).unwrap(), b"SECOND_OK");
    }

    #[test]
    fn managed_path_matcher_covers_cache_root_and_all_legacy_placeholder_forms() {
        let cache = TestDir::new();
        let cached = cache.0.join("batch-1").join("报告 2026.pdf");
        let cached_str = cached.to_str().unwrap();
        assert!(is_managed_clipboard_path_with_root(cached_str, &cache.0));
        assert!(is_managed_clipboard_path_with_root(
            &format!("file://{}/batch-1/%E6%8A%A5%E5%91%8A%202026.pdf", cache.0.display()),
            &cache.0
        ));

        // Sibling prefix must not match.
        let sibling = format!("{}-other/a.txt", cache.0.display());
        assert!(!is_managed_clipboard_path_with_root(&sibling, &cache.0));

        // Legacy placeholder variants must all be recognized so they can never loop back.
        let id = uuid::Uuid::new_v4();
        for variant in [
            format!("/tmp/.rustdesk_{id}"),
            format!("//tmp/.rustdesk_{id}"),
            format!("/private/tmp/.rustdesk_{id}"),
            format!("file:///tmp/.rustdesk_{id}"),
            format!("file:////tmp/.rustdesk_{id}"),
            format!("file:///private/tmp/.rustdesk_{id}"),
        ] {
            assert!(
                is_managed_clipboard_path_with_root(&variant, &cache.0),
                "expected legacy placeholder to match: {variant}"
            );
        }

        assert!(!is_managed_clipboard_path_with_root(
            "/Users/alice/Desktop/report.pdf",
            &cache.0
        ));
        assert!(!is_managed_clipboard_path_with_root(
            "/tmp/.rustdesk_not_a_uuid",
            &cache.0
        ));
    }

    #[test]
    fn skips_excessive_file_count_and_isolates_empty_clipboard_by_conn_id() {
        let src = TestDir::new();
        let cache = TestDir::new();
        let f1 = src.0.join("one.txt");
        let f2 = src.0.join("two.txt");
        let f3 = src.0.join("three.txt");
        std::fs::write(&f1, b"").unwrap();
        std::fs::write(&f2, b"").unwrap();
        std::fs::write(&f3, b"").unwrap();

        let pb = PasteboardHandle::unique_for_test();
        let (tx_out, rx_out) = channel::<(i32, ClipboardFile)>();
        let send_fn: SendDataFn = Arc::new(move |cid, msg| {
            tx_out.send((cid, msg)).unwrap();
            Ok(())
        });

        let mut ctx = PasteboardContext::new_internal(
            pb.clone(),
            cache.0.clone(),
            CacheLimits {
                max_bytes: 1024,
                max_files: 2,
                min_free_headroom_bytes: 0,
            },
            send_fn,
        );

        // 3 files exceed max_files=2 -> ignored without modifying clipboard.
        let cc_before = pb.change_count();
        ctx.server_clip_file(10, format_list_msg()).unwrap();
        let _ = rx_out.recv_timeout(Duration::from_secs(1)).unwrap();
        ctx.server_clip_file(
            10,
            ClipboardFile::FormatDataResponse {
                msg_flags: 1,
                format_data: build_descriptor_pdu(&[f1.clone(), f2.clone(), f3]),
            },
        )
        .unwrap();
        assert_eq!(pb.change_count(), cc_before);

        // 2 empty files succeed synchronously and publish immediately for conn 10.
        ctx.server_clip_file(10, format_list_msg()).unwrap();
        let _ = rx_out.recv_timeout(Duration::from_secs(1)).unwrap();
        ctx.server_clip_file(
            10,
            ClipboardFile::FormatDataResponse {
                msg_flags: 1,
                format_data: build_descriptor_pdu(&[f1, f2]),
            },
        )
        .unwrap();
        let paths = read_pasteboard_file_paths(&pb);
        assert_eq!(paths.len(), 2);
        let batch_dir = paths[0].parent().unwrap().to_path_buf();

        // Emptying unrelated conn 99 must leave conn 10's published files intact.
        assert!(ctx.empty_clipboard(99).unwrap());
        assert_eq!(read_pasteboard_file_paths(&pb).len(), 2);
        assert!(batch_dir.exists());

        // Emptying conn 10 cleans both pasteboard and cache dir.
        assert!(ctx.empty_clipboard(10).unwrap());
        assert!(read_pasteboard_file_paths(&pb).is_empty());
        assert!(!batch_dir.exists());
    }
}

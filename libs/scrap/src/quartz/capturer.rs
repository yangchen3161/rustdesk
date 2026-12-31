use std::{
    ptr,
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
        Arc, Mutex,
    },
};

use block::{Block, ConcreteBlock};
use hbb_common::libc::c_void;

use super::config::Config;
use super::display::Display;
use super::ffi::*;
use super::frame::Frame;

extern "C" {
    fn ScrapSckIsSupported() -> bool;
    fn ScrapSckHasStrictExcludedWindows() -> bool;
    fn ScrapSckCancelPendingCreatesForDisplay(display_id: u32);
    fn ScrapSckCreateCancelGenerationForDisplay(display_id: u32) -> u64;
    fn ScrapCGDisplayCopyBGRA(
        display_id: u32,
        width: usize,
        height: usize,
        pixels: *mut u8,
    ) -> bool;
    fn ScrapSckCapturerCreate(
        display_id: u32,
        width: u32,
        height: u32,
        show_cursor: bool,
        frame_cb: extern "C" fn(*mut c_void, IOSurfaceRef),
        stop_cb: extern "C" fn(*mut c_void),
        user_data: *mut c_void,
        expected_cancel_gen: u64,
    ) -> *mut c_void;
    fn ScrapSckCapturerDestroy(handle: *mut c_void);
    fn ScrapSckSetExcludedWindowIDs(window_ids: *const u32, count: u32) -> bool;
    fn ScrapSckSetBestEffortExcludedPids(pids: *const i32, count: u32);
}

static ACTIVE_CG_CAPTURERS: AtomicUsize = AtomicUsize::new(0);
static CG_UPGRADE_GENERATION: AtomicU64 = AtomicU64::new(0);
static CG_FALLBACK_HOOK: Mutex<Option<fn()>> = Mutex::new(None);
static CG_EXCLUSION_GATE: Mutex<()> = Mutex::new(());

pub fn cancel_pending_sck_creates_for_display(display_id: u32) {
    unsafe { ScrapSckCancelPendingCreatesForDisplay(display_id) }
}

fn check_create_generation(display_id: u32, expected: u64) -> Result<(), CGError> {
    if unsafe { ScrapSckCreateCancelGenerationForDisplay(display_id) } != expected {
        return Err(CGError::InvalidConnection);
    }
    Ok(())
}

pub fn is_sck_supported() -> bool {
    unsafe { ScrapSckIsSupported() }
}

pub fn has_active_cg_capturers() -> bool {
    ACTIVE_CG_CAPTURERS.load(Ordering::Acquire) > 0
}

pub fn request_cg_capturers_upgrade_to_sck() {
    if is_sck_supported() && has_active_cg_capturers() {
        CG_UPGRADE_GENERATION.fetch_add(1, Ordering::AcqRel);
    }
}

pub fn set_cg_fallback_hook(hook: fn()) {
    if let Ok(mut guard) = CG_FALLBACK_HOOK.lock() {
        *guard = Some(hook);
    }
}

pub fn set_excluded_window_ids(window_ids: &[u32]) -> bool {
    if !is_sck_supported() {
        return false;
    }
    if window_ids.is_empty() {
        return unsafe { ScrapSckSetExcludedWindowIDs(ptr::null(), 0) };
    }
    // Fail closed if any active capturer is using legacy CGDisplayStream (which cannot exclude
    // overlay windows), so callers fall back cleanly to Gamma blackout.
    let _gate = CG_EXCLUSION_GATE.lock().unwrap();
    if has_active_cg_capturers() {
        return false;
    }
    unsafe { ScrapSckSetExcludedWindowIDs(window_ids.as_ptr(), window_ids.len() as u32) }
}

/// Registers process IDs whose windows (such as the host Connection Manager
/// floating status bar) should be best-effort excluded from ScreenCaptureKit
/// capture without affecting fail-closed Privacy Wallpaper semantics.
pub fn set_best_effort_excluded_pids(pids: &[i32]) {
    if !is_sck_supported() {
        return;
    }
    if pids.is_empty() {
        unsafe { ScrapSckSetBestEffortExcludedPids(ptr::null(), 0) };
    } else {
        unsafe { ScrapSckSetBestEffortExcludedPids(pids.as_ptr(), pids.len() as u32) };
    }
}

struct SckCallbackContext {
    handler: Box<dyn Fn(Frame)>,
    stopped: Arc<AtomicBool>,
}

extern "C" fn sck_frame_trampoline(user_data: *mut c_void, surface: IOSurfaceRef) {
    if user_data.is_null() || surface.is_null() {
        return;
    }
    let ctx = unsafe { &*(user_data as *const SckCallbackContext) };
    (ctx.handler)(unsafe { Frame::new(surface) });
}

extern "C" fn sck_stop_trampoline(user_data: *mut c_void) {
    if user_data.is_null() {
        return;
    }
    let ctx = unsafe { &*(user_data as *const SckCallbackContext) };
    ctx.stopped.store(true, Ordering::Release);
}

struct CgCapture(u64);

impl CgCapture {
    fn begin(display_id: u32, generation: u64) -> Result<Self, CGError> {
        // Serialize registration with the check + publication of non-empty exclusions.
        // Never call into the main queue while holding either Rust mutex.
        let capture = {
            let _gate = CG_EXCLUSION_GATE.lock().unwrap();
            check_create_generation(display_id, generation)?;
            if unsafe { ScrapSckHasStrictExcludedWindows() } {
                return Err(CGError::InvalidOperation);
            }
            let upgrade = CG_UPGRADE_GENERATION.load(Ordering::Acquire);
            ACTIVE_CG_CAPTURERS.fetch_add(1, Ordering::AcqRel);
            Self(upgrade)
        };
        let hook = *CG_FALLBACK_HOOK.lock().unwrap();
        if let Some(hook) = hook {
            hook();
        }
        Ok(capture)
    }
}

impl Drop for CgCapture {
    fn drop(&mut self) {
        ACTIVE_CG_CAPTURERS.fetch_sub(1, Ordering::AcqRel);
    }
}

enum CapturerBackend {
    Sck {
        handle: *mut c_void,
        ctx: *mut SckCallbackContext,
    },
    Cg {
        stream: CGDisplayStreamRef,
        queue: DispatchQueue,
        cg_stopped: Arc<Mutex<bool>>,
        capture: CgCapture,
    },
    Image(CgCapture),
}

unsafe impl Send for CapturerBackend {}

pub struct Capturer {
    backend: CapturerBackend,
    width: usize,
    height: usize,
    format: PixelFormat,
    display: Display,
    stopped: Arc<AtomicBool>,
}

impl Capturer {
    pub fn new<F: Fn(Frame) + 'static>(
        display: Display,
        width: usize,
        height: usize,
        format: PixelFormat,
        config: Config,
        handler: F,
    ) -> Result<Capturer, CGError> {
        let stopped = Arc::new(AtomicBool::new(false));
        let handler_arc = Arc::new(handler);

        // Prefer ScreenCaptureKit (SCStream) on macOS 12.3+ for BGRA capture so privacy
        // wallpaper windows can be natively excluded via SCContentFilter(excludingWindows:).
        let generation = unsafe { ScrapSckCreateCancelGenerationForDisplay(display.id()) };
        if matches!(format, PixelFormat::Argb8888) && is_sck_supported() {
            let h = handler_arc.clone();
            let ctx = Box::into_raw(Box::new(SckCallbackContext {
                handler: Box::new(move |frame| h(frame)),
                stopped: stopped.clone(),
            }));
            let handle = unsafe {
                ScrapSckCapturerCreate(
                    display.id(),
                    width as u32,
                    height as u32,
                    config.cursor,
                    sck_frame_trampoline,
                    sck_stop_trampoline,
                    ctx as *mut c_void,
                    generation,
                )
            };
            if !handle.is_null() {
                let capturer = Capturer {
                    backend: CapturerBackend::Sck { handle, ctx },
                    width,
                    height,
                    format,
                    display,
                    stopped,
                };
                // A cancellation after native publication still drops the handle before its context.
                check_create_generation(display.id(), generation)?;
                return Ok(capturer);
            }
            unsafe {
                drop(Box::from_raw(ctx));
            }
            check_create_generation(display.id(), generation)?;
        }

        // Fallback: legacy CGDisplayStream (macOS < 12.3 or prelogin/SCStream failure).
        let capture = CgCapture::begin(display.id(), generation)?;
        let stopped = Arc::new(AtomicBool::new(false));
        let cg_stopped = Arc::new(Mutex::new(false));
        let cloned_cg_stopped = cg_stopped.clone();
        let cloned_stopped = stopped.clone();
        let h = handler_arc.clone();
        let block_handler: FrameAvailableHandler =
            ConcreteBlock::new(move |status, _, surface: IOSurfaceRef, _| {
                use self::CGDisplayStreamFrameStatus::*;
                if status == Stopped {
                    if let Ok(mut lock) = cloned_cg_stopped.lock() {
                        *lock = true;
                    }
                    cloned_stopped.store(true, Ordering::Release);
                    return;
                }
                if status == FrameComplete
                    && !surface.is_null()
                    && unsafe {
                        IOSurfaceGetWidth(surface) == width && IOSurfaceGetHeight(surface) == height
                    }
                {
                    h(unsafe { Frame::new(surface) });
                }
            })
            .copy();

        let queue = unsafe {
            dispatch_queue_create(
                b"quadrupleslap.scrap\0".as_ptr() as *const i8,
                ptr::null_mut(),
            )
        };

        let stream = unsafe {
            let cfg_dict = config.build();
            let stream = CGDisplayStreamCreateWithDispatchQueue(
                display.id(),
                width,
                height,
                format,
                cfg_dict,
                queue,
                &*block_handler as *const Block<_, _> as *const c_void,
            );
            CFRelease(cfg_dict);
            stream
        };

        let status = if stream.is_null() {
            CGError::CannotComplete
        } else {
            unsafe { CGDisplayStreamStart(stream) }
        };
        match status {
            CGError::Success => Ok(Capturer {
                backend: CapturerBackend::Cg {
                    stream,
                    queue,
                    cg_stopped,
                    capture,
                },
                width,
                height,
                format,
                display,
                stopped,
            }),
            x => {
                unsafe {
                    if !stream.is_null() {
                        CFRelease(stream);
                    }
                    dispatch_release(queue);
                }
                if format != PixelFormat::Argb8888 {
                    return Err(x);
                }
                let capturer = Capturer {
                    backend: CapturerBackend::Image(capture),
                    width,
                    height,
                    format,
                    display,
                    stopped: Arc::new(AtomicBool::new(false)),
                };
                // Fail creation promptly if polling is also unavailable (e.g. no permission).
                handler_arc(capturer.poll_image()?.ok_or(x)?);
                Ok(capturer)
            }
        }
    }

    pub(crate) fn poll_image(&self) -> Result<Option<Frame>, CGError> {
        if !matches!(self.backend, CapturerBackend::Image(_)) {
            return Ok(None);
        }
        let stride = self.width.checked_mul(4).ok_or(CGError::RangeCheck)?;
        let size = stride.checked_mul(self.height).ok_or(CGError::RangeCheck)?;
        let mut bgra = vec![0; size];
        if !unsafe {
            ScrapCGDisplayCopyBGRA(
                self.display.id(),
                self.width,
                self.height,
                bgra.as_mut_ptr(),
            )
        } {
            return Err(CGError::CannotComplete);
        }
        Ok(Some(Frame::from_bgra(bgra, stride)))
    }

    pub fn is_stopped(&self) -> bool {
        if self.stopped.load(Ordering::Acquire) {
            return true;
        }
        match &self.backend {
            CapturerBackend::Cg { capture, .. } | CapturerBackend::Image(capture) => {
                CG_UPGRADE_GENERATION.load(Ordering::Acquire) != capture.0
            }
            CapturerBackend::Sck { .. } => false,
        }
    }

    pub fn width(&self) -> usize {
        self.width
    }
    pub fn height(&self) -> usize {
        self.height
    }
    pub fn format(&self) -> PixelFormat {
        self.format
    }
    pub fn display(&self) -> Display {
        self.display
    }
}

impl Drop for Capturer {
    fn drop(&mut self) {
        match &self.backend {
            CapturerBackend::Sck { handle, ctx } => unsafe {
                // Destroy stops SCStream and waits for any in-flight callback under cb_mutex,
                // guaranteeing `ctx` is never accessed after free.
                ScrapSckCapturerDestroy(*handle);
                drop(Box::from_raw(*ctx));
            },
            CapturerBackend::Cg {
                stream,
                queue,
                cg_stopped,
                ..
            } => {
                unsafe {
                    let _ = CGDisplayStreamStop(*stream);
                    let wait_start = std::time::Instant::now();
                    loop {
                        if *cg_stopped.lock().unwrap()
                            || wait_start.elapsed() > std::time::Duration::from_secs(2)
                        {
                            break;
                        }
                        std::thread::sleep(std::time::Duration::from_millis(30));
                    }
                    CFRelease(*stream);
                    dispatch_release(*queue);
                }
            }
            CapturerBackend::Image(_) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn obsolete_generation_rejected_at_native_entry_and_rust_publication() {
        let id = u32::MAX - 1;
        let generation = unsafe { ScrapSckCreateCancelGenerationForDisplay(id) };
        cancel_pending_sck_creates_for_display(id);
        let handle = unsafe {
            ScrapSckCapturerCreate(
                id,
                16,
                16,
                false,
                sck_frame_trampoline,
                sck_stop_trampoline,
                ptr::null_mut(),
                generation,
            )
        };
        assert!(handle.is_null());
        assert!(matches!(
            check_create_generation(id, generation),
            Err(CGError::InvalidConnection)
        ));
    }

    #[test]
    fn cancelled_display_cannot_fall_back_to_cg_or_cancel_another_display() {
        let generation = |id| unsafe { ScrapSckCreateCancelGenerationForDisplay(id) };
        let (first, second) = (generation(101), generation(102));
        cancel_pending_sck_creates_for_display(101);
        assert!(matches!(
            CgCapture::begin(101, first),
            Err(CGError::InvalidConnection)
        ));
        assert_eq!(generation(102), second);
    }
}

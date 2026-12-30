pub use self::capturer::{
    cancel_pending_sck_creates_for_display, has_active_cg_capturers, is_sck_supported,
    request_cg_capturers_upgrade_to_sck, set_best_effort_excluded_pids, set_cg_fallback_hook,
    set_excluded_window_ids, Capturer,
};
pub use self::config::Config;
pub use self::display::{
    compute_adaptive_capture_dimensions, get_mobile_max_long_edge, set_mobile_max_long_edge,
    Display,
};
pub use self::ffi::{CGError, PixelFormat};
pub use self::frame::Frame;

mod capturer;
mod config;
mod display;
pub mod ffi;
mod frame;

use std::sync::{Arc, Mutex};

lazy_static::lazy_static! {
    pub static ref ENABLE_RETINA: Arc<Mutex<bool>> = Arc::new(Mutex::new(true));
}

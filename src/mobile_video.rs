#![allow(dead_code)]

use scrap::CodecFormat;

/// Native mobile decoder status codes shared between Rust, iOS Swift (VideoToolbox),
/// and Android Kotlin (MediaCodec).
pub const MOBILE_DECODE_ERROR: i32 = -1;
pub const MOBILE_DECODE_NEED_MORE: i32 = 0;
pub const MOBILE_DECODE_RENDERED: i32 = 1;
pub const MOBILE_DECODE_NEED_KEYFRAME: i32 = 2;

/// Codec identifiers passed across the C-ABI / JNI boundary.
pub const MOBILE_CODEC_H264: i32 = 1;
pub const MOBILE_CODEC_H265: i32 = 2;

/// Async event types pushed from Android Kotlin MediaCodec callback to Rust.
pub const ANDROID_VIDEO_EVENT_FRAME_RENDERED: i32 = 1;
pub const ANDROID_VIDEO_EVENT_NEED_KEYFRAME: i32 = 2;

/// Number of consecutive hardware decode errors before automatically falling back
/// to software decoding for the current codec in this session.
pub const MOBILE_HW_MAX_CONSECUTIVE_ERRORS: usize = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MobileDecodeResult {
    Rendered { width: usize, height: usize },
    NeedMore,
    NeedKeyframe,
    Error,
}

#[inline]
pub fn codec_format_to_mobile_id(format: CodecFormat) -> Option<i32> {
    match format {
        CodecFormat::H264 => Some(MOBILE_CODEC_H264),
        CodecFormat::H265 => Some(MOBILE_CODEC_H265),
        _ => None,
    }
}

/// Unpacks the 64-bit return value from Android's `LumeVideoTextureManager.decodeFrame`:
/// - `< 0`: `MobileDecodeResult::Error`
/// - `status == 0`: `MobileDecodeResult::NeedMore`
/// - `status == 1`: `MobileDecodeResult::Rendered { width, height }`
///   where bits `16..32` carry `width` and bits `0..16` carry `height`.
/// - `status == 2`: `MobileDecodeResult::NeedKeyframe`
#[inline]
pub fn unpack_mobile_decode_result(packed: i64) -> MobileDecodeResult {
    if packed < 0 {
        return MobileDecodeResult::Error;
    }
    let status = ((packed >> 48) & 0xFFFF) as i32;
    match status {
        MOBILE_DECODE_RENDERED => {
            let width = ((packed >> 16) & 0xFFFF) as usize;
            let height = (packed & 0xFFFF) as usize;
            MobileDecodeResult::Rendered { width, height }
        }
        MOBILE_DECODE_NEED_KEYFRAME => MobileDecodeResult::NeedKeyframe,
        MOBILE_DECODE_NEED_MORE => MobileDecodeResult::NeedMore,
        _ => MobileDecodeResult::Error,
    }
}

#[inline]
pub fn pack_mobile_decode_result(status: i32, width: usize, height: usize) -> i64 {
    if status < 0 {
        return -1;
    }
    ((status as i64 & 0xFFFF) << 48)
        | ((width as i64 & 0xFFFF) << 16)
        | (height as i64 & 0xFFFF)
}

#[inline]
pub fn update_decode_ms_ewma(prev: Option<f32>, sample_ms: f32) -> f32 {
    match prev {
        Some(p) if p.is_finite() => p * 0.75 + sample_ms * 0.25,
        _ => sample_ms,
    }
}

#[cfg(target_os = "ios")]
pub const HW_DECODE_MODE_LABEL: &str = "HW (VT)";
#[cfg(target_os = "android")]
pub const HW_DECODE_MODE_LABEL: &str = "HW (MC)";
#[cfg(not(any(target_os = "ios", target_os = "android")))]
pub const HW_DECODE_MODE_LABEL: &str = "HW";

pub const SW_GPU_DECODE_MODE_LABEL: &str = "SW (GPU)";
pub const SW_CPU_DECODE_MODE_LABEL: &str = "SW (CPU)";

#[derive(Debug, Default, Clone, Copy, PartialEq)]
pub struct AsyncRenderMetricsDelta {
    pub frame_count: usize,
    pub decode_ms: Option<f32>,
}

struct AsyncSurfaceMetrics {
    frame_count: usize,
    decode_ms: Option<f32>,
}

lazy_static::lazy_static! {
    static ref ASYNC_RENDER_METRICS: std::sync::Mutex<std::collections::HashMap<usize, AsyncSurfaceMetrics>> =
        std::sync::Mutex::new(std::collections::HashMap::new());
}

/// Record one asynchronously rendered hardware video frame for `surface_handle`.
/// `decode_us`: non-negative decode latency in microseconds if measured, or `< 0` if unknown.
pub fn record_async_frame_rendered(surface_handle: usize, decode_us: i32) {
    if surface_handle == 0 {
        return;
    }
    let sample_ms = if decode_us >= 0 {
        Some(decode_us as f32 / 1000.0)
    } else {
        None
    };
    let mut map = ASYNC_RENDER_METRICS.lock().unwrap();
    let entry = map.entry(surface_handle).or_insert(AsyncSurfaceMetrics {
        frame_count: 0,
        decode_ms: None,
    });
    entry.frame_count = entry.frame_count.saturating_add(1);
    if let Some(ms) = sample_ms {
        entry.decode_ms = Some(update_decode_ms_ewma(entry.decode_ms, ms));
    }
}

/// Drain the accumulated async frame count (resetting it to 0) and return the
/// latest smoothed decode latency for `surface_handle`.
pub fn take_async_render_metrics(surface_handle: usize) -> AsyncRenderMetricsDelta {
    if surface_handle == 0 {
        return AsyncRenderMetricsDelta::default();
    }
    let mut map = ASYNC_RENDER_METRICS.lock().unwrap();
    let Some(entry) = map.get_mut(&surface_handle) else {
        return AsyncRenderMetricsDelta::default();
    };
    let frame_count = std::mem::take(&mut entry.frame_count);
    AsyncRenderMetricsDelta {
        frame_count,
        decode_ms: entry.decode_ms,
    }
}

pub fn clear_async_render_metrics(surface_handle: usize) {
    if surface_handle == 0 {
        return;
    }
    ASYNC_RENDER_METRICS.lock().unwrap().remove(&surface_handle);
}

// ---------------------------------------------------------------------------
// iOS C-ABI callbacks registered by AppDelegate / LumeVideoTextureManager.swift
// ---------------------------------------------------------------------------
#[cfg(target_os = "ios")]
mod ios_bridge {
    use super::*;
    use std::sync::RwLock;

    pub type LumeIosDecodeFn = unsafe extern "C" fn(
        surface_handle: usize,
        codec_type: i32,
        data: *const u8,
        len: usize,
        out_width: *mut i32,
        out_height: *mut i32,
    ) -> i32;

    pub type LumeIosPresentRgbaFn = unsafe extern "C" fn(
        surface_handle: usize,
        data: *const u8,
        len: usize,
        width: i32,
        height: i32,
        bytes_per_row: i32,
    ) -> i32;

    pub type LumeIosResetDecoderFn = unsafe extern "C" fn(surface_handle: usize);

    #[derive(Clone, Copy, Default)]
    struct Callbacks {
        decode_fn: Option<LumeIosDecodeFn>,
        present_rgba_fn: Option<LumeIosPresentRgbaFn>,
        reset_fn: Option<LumeIosResetDecoderFn>,
    }

    lazy_static::lazy_static! {
        static ref IOS_VIDEO_CALLBACKS: RwLock<Callbacks> = RwLock::new(Callbacks::default());
    }

    #[no_mangle]
    pub extern "C" fn lume_ios_register_video_callbacks(
        decode_fn: Option<LumeIosDecodeFn>,
        present_rgba_fn: Option<LumeIosPresentRgbaFn>,
        reset_fn: Option<LumeIosResetDecoderFn>,
    ) {
        let mut guard = IOS_VIDEO_CALLBACKS.write().unwrap();
        guard.decode_fn = decode_fn;
        guard.present_rgba_fn = present_rgba_fn;
        guard.reset_fn = reset_fn;
        hbb_common::log::info!(
            "lume_ios_register_video_callbacks registered: decode={}, rgba={}, reset={}",
            decode_fn.is_some(),
            present_rgba_fn.is_some(),
            reset_fn.is_some()
        );
    }

    pub fn is_available() -> bool {
        IOS_VIDEO_CALLBACKS.read().unwrap().decode_fn.is_some()
    }

    pub fn decode_frame(
        surface_handle: usize,
        codec_id: i32,
        data: &[u8],
    ) -> MobileDecodeResult {
        if surface_handle == 0 || data.is_empty() {
            return MobileDecodeResult::NeedMore;
        }
        let decode_fn = IOS_VIDEO_CALLBACKS.read().unwrap().decode_fn;
        let Some(func) = decode_fn else {
            return MobileDecodeResult::Error;
        };
        let mut out_w: i32 = 0;
        let mut out_h: i32 = 0;
        let status = unsafe {
            func(
                surface_handle,
                codec_id,
                data.as_ptr(),
                data.len(),
                &mut out_w as *mut i32,
                &mut out_h as *mut i32,
            )
        };
        match status {
            MOBILE_DECODE_RENDERED => MobileDecodeResult::Rendered {
                width: out_w.max(0) as usize,
                height: out_h.max(0) as usize,
            },
            MOBILE_DECODE_NEED_KEYFRAME => MobileDecodeResult::NeedKeyframe,
            MOBILE_DECODE_NEED_MORE => MobileDecodeResult::NeedMore,
            _ => MobileDecodeResult::Error,
        }
    }

    pub fn present_rgba(surface_handle: usize, rgba: &scrap::ImageRgb) -> bool {
        if surface_handle == 0 || rgba.raw.is_empty() || rgba.w == 0 || rgba.h == 0 {
            return false;
        }
        let present_fn = IOS_VIDEO_CALLBACKS.read().unwrap().present_rgba_fn;
        let Some(func) = present_fn else {
            return false;
        };
        let align = rgba.align().max(1);
        let bytes_per_row = (rgba.w * 4 + align - 1) & !(align - 1);
        unsafe {
            func(
                surface_handle,
                rgba.raw.as_ptr(),
                rgba.raw.len(),
                rgba.w as i32,
                rgba.h as i32,
                bytes_per_row as i32,
            ) != 0
        }
    }

    pub fn reset_decoder(surface_handle: usize) {
        if surface_handle == 0 {
            return;
        }
        if let Some(func) = IOS_VIDEO_CALLBACKS.read().unwrap().reset_fn {
            unsafe {
                func(surface_handle);
            }
        }
    }
}

#[cfg(target_os = "ios")]
pub fn is_hw_decoder_available() -> bool {
    ios_bridge::is_available()
}

#[cfg(target_os = "ios")]
pub fn decode_frame(
    surface_handle: usize,
    format: CodecFormat,
    _hint_width: usize,
    _hint_height: usize,
    data: &[u8],
) -> MobileDecodeResult {
    let Some(codec_id) = codec_format_to_mobile_id(format) else {
        return MobileDecodeResult::Error;
    };
    ios_bridge::decode_frame(surface_handle, codec_id, data)
}

#[cfg(target_os = "ios")]
pub fn present_rgba(surface_handle: usize, rgba: &scrap::ImageRgb) -> bool {
    ios_bridge::present_rgba(surface_handle, rgba)
}

#[cfg(target_os = "ios")]
pub fn reset_decoder(surface_handle: usize) {
    ios_bridge::reset_decoder(surface_handle)
}

// ---------------------------------------------------------------------------
// Android JNI bridge (calls LumeVideoTextureManager in Kotlin)
// ---------------------------------------------------------------------------
#[cfg(target_os = "android")]
pub fn is_hw_decoder_available() -> bool {
    scrap::android::ffi::has_video_texture_manager()
}

#[cfg(target_os = "android")]
pub fn decode_frame(
    surface_handle: usize,
    format: CodecFormat,
    hint_width: usize,
    hint_height: usize,
    data: &[u8],
) -> MobileDecodeResult {
    if surface_handle == 0 || data.is_empty() {
        return MobileDecodeResult::NeedMore;
    }
    let Some(codec_id) = codec_format_to_mobile_id(format) else {
        return MobileDecodeResult::Error;
    };
    let packed = scrap::android::ffi::decode_video_frame(
        surface_handle as i64,
        codec_id,
        hint_width as i32,
        hint_height as i32,
        data,
    );
    unpack_mobile_decode_result(packed)
}

#[cfg(target_os = "android")]
pub fn reset_decoder(surface_handle: usize) {
    if surface_handle != 0 {
        clear_async_render_metrics(surface_handle);
        scrap::android::ffi::reset_video_decoder(surface_handle as i64);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pack_and_unpack_rendered_dimensions() {
        let packed = pack_mobile_decode_result(MOBILE_DECODE_RENDERED, 3024, 1964);
        assert_eq!(
            unpack_mobile_decode_result(packed),
            MobileDecodeResult::Rendered {
                width: 3024,
                height: 1964
            }
        );
    }

    #[test]
    fn pack_and_unpack_control_statuses() {
        assert_eq!(
            unpack_mobile_decode_result(pack_mobile_decode_result(MOBILE_DECODE_NEED_MORE, 0, 0)),
            MobileDecodeResult::NeedMore
        );
        assert_eq!(
            unpack_mobile_decode_result(pack_mobile_decode_result(
                MOBILE_DECODE_NEED_KEYFRAME,
                0,
                0
            )),
            MobileDecodeResult::NeedKeyframe
        );
        assert_eq!(
            unpack_mobile_decode_result(pack_mobile_decode_result(MOBILE_DECODE_ERROR, 0, 0)),
            MobileDecodeResult::Error
        );
        assert_eq!(unpack_mobile_decode_result(-42), MobileDecodeResult::Error);
    }

    #[test]
    fn decode_ms_ewma_converges_smoothly() {
        let first = update_decode_ms_ewma(None, 2.0);
        assert!((first - 2.0).abs() < 1e-6);
        let second = update_decode_ms_ewma(Some(first), 1.0);
        assert!((second - 1.75).abs() < 1e-6);
    }

    #[test]
    fn async_render_metrics_tracks_frames_and_drains_cleanly() {
        let h: usize = 0xDEAD_BEEF_1234;
        clear_async_render_metrics(h);

        record_async_frame_rendered(0, 2000);
        assert_eq!(take_async_render_metrics(0), AsyncRenderMetricsDelta::default());

        record_async_frame_rendered(h, 4000); // 4.0 ms
        record_async_frame_rendered(h, 2000); // EWMA: 4.0 * 0.75 + 2.0 * 0.25 = 3.5 ms
        record_async_frame_rendered(h, -1); // unknown latency still counts frame

        let delta1 = take_async_render_metrics(h);
        assert_eq!(delta1.frame_count, 3);
        assert!((delta1.decode_ms.unwrap() - 3.5).abs() < 1e-5);

        // Second drain returns 0 frames while preserving last EWMA decode_ms
        let delta2 = take_async_render_metrics(h);
        assert_eq!(delta2.frame_count, 0);
        assert!((delta2.decode_ms.unwrap() - 3.5).abs() < 1e-5);

        clear_async_render_metrics(h);
        assert_eq!(take_async_render_metrics(h), AsyncRenderMetricsDelta::default());
    }
}

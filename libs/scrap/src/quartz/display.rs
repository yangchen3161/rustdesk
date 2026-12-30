use std::{
    mem,
    sync::atomic::{AtomicUsize, Ordering},
};

use super::ffi::*;

static MOBILE_MAX_LONG_EDGE: AtomicUsize = AtomicUsize::new(0);

pub fn set_mobile_max_long_edge(max_long_edge: Option<usize>) {
    MOBILE_MAX_LONG_EDGE.store(max_long_edge.unwrap_or(0), Ordering::Release);
}

pub fn get_mobile_max_long_edge() -> Option<usize> {
    let limit = MOBILE_MAX_LONG_EDGE.load(Ordering::Acquire);
    (limit != 0).then_some(limit)
}

pub fn compute_adaptive_capture_dimensions(
    logical_w: usize,
    logical_h: usize,
    backing_scale: f64,
    enable_retina: bool,
    mobile_max_long_edge: Option<usize>,
) -> (usize, usize, f64) {
    let (mut w, mut h) = if enable_retina && backing_scale > 1.0 {
        (
            (logical_w as f64 * backing_scale).round() as usize,
            (logical_h as f64 * backing_scale).round() as usize,
        )
    } else {
        (logical_w, logical_h)
    };
    let long = w.max(h);
    if let Some(limit) = mobile_max_long_edge.filter(|&n| n >= 2 && long > 1920 && long > n) {
        // Both dimensions must be even for 4:2:0. Round to the closest pair of pixels.
        let pairs = limit / 2;
        let scaled =
            |n| ((n as f64 / long as f64 * pairs as f64).round() as usize).clamp(1, pairs) * 2;
        (w, h) = (scaled(w), scaled(h));
    }
    let scale = if logical_w > 0 {
        w as f64 / logical_w as f64
    } else {
        1.0
    };
    (w, h, scale)
}

#[derive(PartialEq, Eq, Debug, Clone, Copy)]
#[repr(C)]
pub struct Display(u32);

impl Display {
    pub fn primary() -> Display {
        Display(unsafe { CGMainDisplayID() })
    }

    pub fn online() -> Result<Vec<Display>, CGError> {
        unsafe {
            #[allow(invalid_value)]
            let mut arr: [u32; 16] = mem::MaybeUninit::uninit().assume_init();
            let mut len: u32 = 0;

            match CGGetOnlineDisplayList(16, arr.as_mut_ptr(), &mut len) {
                CGError::Success => (),
                x => return Err(x),
            }

            let mut res = Vec::with_capacity(16);
            for i in 0..len as usize {
                res.push(Display(*arr.get_unchecked(i)));
            }
            Ok(res)
        }
    }

    pub fn id(self) -> u32 {
        self.0
    }

    pub fn logical_size(id: u32) -> (usize, usize) {
        unsafe { (CGDisplayPixelsWide(id), CGDisplayPixelsHigh(id)) }
    }

    pub(crate) fn dimensions(self) -> (usize, usize, f64) {
        let (w, h) = Self::logical_size(self.0);
        compute_adaptive_capture_dimensions(
            w,
            h,
            unsafe { BackingScaleFactor(self.0) as f64 },
            *super::ENABLE_RETINA.lock().unwrap(),
            get_mobile_max_long_edge(),
        )
    }

    pub fn width(self) -> usize {
        self.dimensions().0
    }

    pub fn height(self) -> usize {
        self.dimensions().1
    }

    pub fn is_builtin(self) -> bool {
        unsafe { CGDisplayIsBuiltin(self.0) != 0 }
    }

    pub fn is_primary(self) -> bool {
        unsafe { CGDisplayIsMain(self.0) != 0 }
    }

    pub fn is_active(self) -> bool {
        unsafe { CGDisplayIsActive(self.0) != 0 }
    }

    pub fn is_online(self) -> bool {
        unsafe { CGDisplayIsOnline(self.0) != 0 }
    }

    pub fn scale(self) -> f64 {
        self.dimensions().2
    }

    pub fn bounds(self) -> CGRect {
        unsafe { CGDisplayBounds(self.0) }
    }
}

#[cfg(test)]
mod tests {
    use super::compute_adaptive_capture_dimensions as dimensions;

    #[test]
    fn mobile_capture_preserves_aspect_and_obeys_even_limit() {
        for (w, h, expected) in [
            (1352, 878, (1600, 1040)),
            (1728, 1117, (1600, 1034)),
            (1920, 1080, (1600, 900)),
            (1080, 1920, (900, 1600)),
        ] {
            let (cw, ch, scale) = dimensions(w, h, 2., true, Some(1600));
            assert_eq!((cw, ch), expected);
            assert_eq!(scale, cw as f64 / w as f64);
        }
        assert_eq!(dimensions(2048, 1, 1., false, Some(1601)).0, 1600);
        assert_eq!(dimensions(2048, 1, 1., false, Some(2)).1, 2);
    }

    #[test]
    fn native_capture_without_mobile_limit_or_below_threshold() {
        for limit in [None, Some(1), Some(3840)] {
            assert_eq!(dimensions(1920, 1080, 2., true, limit), (3840, 2160, 2.));
        }
        assert_eq!(
            dimensions(1920, 1080, 1., true, Some(1600)),
            (1920, 1080, 1.)
        );
        assert_eq!(
            dimensions(1920, 1080, 2., false, Some(1600)),
            (1920, 1080, 1.)
        );
    }
}

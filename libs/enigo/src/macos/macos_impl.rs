use core_graphics;
// TODO(dustin): use only the things i need

use self::core_graphics::display::*;
use self::core_graphics::event::*;
use self::core_graphics::event_source::*;
use std::collections::HashMap as Map;
use std::ffi::c_void;
use std::ffi::CStr;
use std::os::raw::*;
use std::ptr::null_mut;

use crate::macos::keycodes::*;
use crate::{Key, KeyboardControllable, MouseButton, MouseControllable};
use objc::runtime::Class;

struct MyCGEvent;
type TISInputSourceRef = *mut c_void;
type CFDataRef = *const c_void;
type OptionBits = u32;
type OSStatus = i32;
type UniChar = u16;
type UniCharCount = usize;
type Boolean = c_uchar;
type CFStringEncoding = u32;

#[repr(C)]
#[derive(Debug, Copy, Clone)]
struct __CFString([u8; 0]);
type CFStringRef = *const __CFString;

#[allow(non_upper_case_globals)]
const kCFStringEncodingUTF8: u32 = 134_217_984;
#[allow(non_upper_case_globals)]
const kUCKeyActionDisplay: u16 = 3;
#[allow(non_upper_case_globals)]
const kUCKeyTranslateDeadKeysBit: OptionBits = 1 << 31;
const BUF_LEN: usize = 4;
const KEYBOARD_ERROR_LOG_INTERVAL: std::time::Duration = std::time::Duration::from_secs(5);

const MOUSE_EVENT_BUTTON_NUMBER_BACK: i64 = 3;
const MOUSE_EVENT_BUTTON_NUMBER_FORWARD: i64 = 4;

/// The event source user data value of cgevent.
pub const ENIGO_INPUT_EXTRA_VALUE: i64 = 100;

const NX_DEVICELCTLKEYMASK: u64 = 0x0000_0001;
const NX_DEVICELSHIFTKEYMASK: u64 = 0x0000_0002;
const NX_DEVICERSHIFTKEYMASK: u64 = 0x0000_0004;
const NX_DEVICELCMDKEYMASK: u64 = 0x0000_0008;
const NX_DEVICERCMDKEYMASK: u64 = 0x0000_0010;
const NX_DEVICELALTKEYMASK: u64 = 0x0000_0020;
const NX_DEVICERALTKEYMASK: u64 = 0x0000_0040;
const NX_DEVICERCTLKEYMASK: u64 = 0x0000_2000;

const CG_EVENT_FLAG_SHIFT: u64 = 0x0002_0000;
const CG_EVENT_FLAG_CONTROL: u64 = 0x0004_0000;
const CG_EVENT_FLAG_ALTERNATE: u64 = 0x0008_0000;
const CG_EVENT_FLAG_COMMAND: u64 = 0x0010_0000;

#[allow(improper_ctypes)]
#[allow(non_snake_case)]
#[link(name = "ApplicationServices", kind = "framework")]
#[link(name = "Carbon", kind = "framework")]
extern "C" {
    fn CFDataGetBytePtr(theData: CFDataRef) -> *const u8;
    fn TISCopyCurrentKeyboardInputSource() -> TISInputSourceRef;
    fn TISCopyCurrentKeyboardLayoutInputSource() -> TISInputSourceRef;
    fn TISCopyCurrentASCIICapableKeyboardLayoutInputSource() -> TISInputSourceRef;
    static kTISPropertyUnicodeKeyLayoutData: *mut c_void;
    static kTISPropertyInputSourceID: *mut c_void;
    fn UCKeyTranslate(
        keyLayoutPtr: *const u8, //*const UCKeyboardLayout,
        virtualKeyCode: u16,
        keyAction: u16,
        modifierKeyState: u32,
        keyboardType: u32,
        keyTranslateOptions: OptionBits,
        deadKeyState: *mut u32,
        maxStringLength: UniCharCount,
        actualStringLength: *mut UniCharCount,
        unicodeString: *mut [UniChar; BUF_LEN],
    ) -> OSStatus;
    fn LMGetKbdType() -> u8;
    fn CFStringGetCString(
        theString: CFStringRef,
        buffer: *mut c_char,
        bufferSize: CFIndex,
        encoding: CFStringEncoding,
    ) -> Boolean;

    fn CGEventPost(tapLocation: CGEventTapLocation, event: *mut MyCGEvent);
    fn CGEventGetFlags(event: *mut MyCGEvent) -> u64;
    fn CGEventSetFlags(event: *mut MyCGEvent, flags: u64);
    fn CGEventSetIntegerValueField(event: *mut MyCGEvent, field: u32, value: i64);
    // Actually return CFDataRef which is const here, but for coding convenience, return *mut c_void
    fn TISGetInputSourceProperty(source: TISInputSourceRef, property: *const c_void)
        -> *mut c_void;
    // not present in servo/core-graphics
    fn CGEventCreateScrollWheelEvent(
        source: &CGEventSourceRef,
        units: ScrollUnit,
        wheelCount: u32,
        wheel1: i32,
        ...
    ) -> *mut MyCGEvent;
    fn CGEventSourceKeyState(stateID: i32, key: u16) -> bool;
    fn CGEventSourceFlagsState(stateID: i32) -> u64;
}

#[repr(C)]
#[derive(Clone, Copy)]
struct NSPoint {
    x: f64,
    y: f64,
}

// not present in servo/core-graphics
#[allow(dead_code)]
#[derive(Debug)]
enum ScrollUnit {
    Pixel = 0,
    Line = 1,
}
// hack

/// The main struct for handling the event emitting
pub struct Enigo {
    event_source: Option<CGEventSource>,
    double_click_interval: u32,
    last_click_time: Option<std::time::Instant>,
    multiple_click: i64,
    ignore_flags: bool,
    flags: CGEventFlags,
    suppressed_modifiers: u64,
    suppressed_hid_modifiers: u64,
    char_to_vkey_map: Map<String, Map<char, CGKeyCode>>,
}

impl Enigo {
    /// Set if ignore flags when posting events.
    pub fn set_ignore_flags(&mut self, ignore: bool) {
        self.ignore_flags = ignore;
    }

    ///
    pub fn reset_flag(&mut self) {
        self.flags = CGEventFlags::CGEventFlagNull;
        self.suppressed_modifiers = 0;
        self.suppressed_hid_modifiers = 0;
    }

    /// Clear transient modifier suppression accumulated by `key_up` without
    /// altering `self.flags` (used after mouse-down recovery so Legacy drags
    /// retain held modifier flags).
    pub fn clear_suppressed_modifiers(&mut self) {
        self.suppressed_modifiers = 0;
        self.suppressed_hid_modifiers = 0;
    }

    fn modifier_device_mask(key: &Key) -> u64 {
        match key {
            Key::Shift => NX_DEVICELSHIFTKEYMASK,
            Key::RightShift => NX_DEVICERSHIFTKEYMASK,
            Key::Control => NX_DEVICELCTLKEYMASK,
            Key::RightControl => NX_DEVICERCTLKEYMASK,
            Key::Alt | Key::Option => NX_DEVICELALTKEYMASK,
            Key::RightAlt => NX_DEVICERALTKEYMASK,
            Key::Meta | Key::Command | Key::Super | Key::Windows => NX_DEVICELCMDKEYMASK,
            Key::RWin => NX_DEVICERCMDKEYMASK,
            _ => 0,
        }
    }

    fn strip_suppressed_modifiers(raw_flags: u64, suppressed_dev_bits: u64) -> u64 {
        if suppressed_dev_bits == 0 {
            return raw_flags;
        }
        let mut flags = raw_flags & !suppressed_dev_bits;
        for (left, right, generic) in [
            (
                NX_DEVICELSHIFTKEYMASK,
                NX_DEVICERSHIFTKEYMASK,
                CG_EVENT_FLAG_SHIFT,
            ),
            (
                NX_DEVICELCTLKEYMASK,
                NX_DEVICERCTLKEYMASK,
                CG_EVENT_FLAG_CONTROL,
            ),
            (
                NX_DEVICELALTKEYMASK,
                NX_DEVICERALTKEYMASK,
                CG_EVENT_FLAG_ALTERNATE,
            ),
            (
                NX_DEVICELCMDKEYMASK,
                NX_DEVICERCMDKEYMASK,
                CG_EVENT_FLAG_COMMAND,
            ),
        ] {
            let pair = left | right;
            if (suppressed_dev_bits & pair) != 0 && (flags & pair) == 0 {
                flags &= !generic;
            }
        }
        flags
    }

    #[allow(non_upper_case_globals)]
    fn macos_modifier_key_from_keycode(keycode: u16) -> Option<Key> {
        match keycode {
            kVK_Shift => Some(Key::Shift),
            kVK_RightShift => Some(Key::RightShift),
            kVK_Control => Some(Key::Control),
            kVK_RightControl => Some(Key::RightControl),
            kVK_Option => Some(Key::Alt),
            kVK_RightOption => Some(Key::RightAlt),
            kVK_Command => Some(Key::Meta),
            kVK_RIGHT_COMMAND => Some(Key::RWin),
            _ => None,
        }
    }

    fn modifier_settled_for_session(comb_flags: u64, key: &Key, expected_down: bool) -> bool {
        Self::modifier_down_from_flags(comb_flags, key) == Some(expected_down)
    }

    fn suppressed_modifiers_cleared(
        comb_flags: u64,
        hid_flags: u64,
        suppressed_session: u64,
        suppressed_hid: u64,
    ) -> bool {
        Self::strip_suppressed_modifiers(comb_flags, suppressed_session) == comb_flags
            && Self::strip_suppressed_modifiers(hid_flags, suppressed_hid) == hid_flags
    }

    /// Wait briefly until WindowServer reflects a macOS modifier keycode
    /// transition in `CombinedSessionState` (where both `VirtualInput` and
    /// `Enigo` inject on `CGEventTapLocation::Session`), so an immediately
    /// queued `MouseMoved`/`MouseDown`/keystroke inherits the exact updated
    /// flags without reading stale state. No-op for non-modifier keycodes.
    pub fn wait_for_macos_modifier_keycode(
        keycode: u16,
        expected_down: bool,
        max_wait: std::time::Duration,
    ) {
        let Some(key) = Self::macos_modifier_key_from_keycode(keycode) else {
            return;
        };
        const K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION_STATE: i32 = 0;
        let deadline = std::time::Instant::now() + max_wait;
        loop {
            let comb =
                unsafe { CGEventSourceFlagsState(K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION_STATE) };
            if Self::modifier_settled_for_session(comb, &key, expected_down) {
                break;
            }
            if std::time::Instant::now() >= deadline {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    }

    /// Wait briefly until WindowServer reflects modifier releases issued via
    /// `key_up` in `CombinedSessionState` (and in `HIDSystemState` if a stuck
    /// HID-layer modifier was also released), so the next queued event cannot
    /// read stale flags. No-op when no modifier was released.
    pub fn wait_until_suppressed_modifiers_cleared(&self, max_wait: std::time::Duration) {
        if self.suppressed_modifiers == 0 && self.suppressed_hid_modifiers == 0 {
            return;
        }
        const K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION_STATE: i32 = 0;
        const K_CG_EVENT_SOURCE_STATE_HID_SYSTEM_STATE: i32 = 1;
        let deadline = std::time::Instant::now() + max_wait;
        loop {
            let comb =
                unsafe { CGEventSourceFlagsState(K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION_STATE) };
            let hid = if self.suppressed_hid_modifiers != 0 {
                unsafe { CGEventSourceFlagsState(K_CG_EVENT_SOURCE_STATE_HID_SYSTEM_STATE) }
            } else {
                0
            };
            if Self::suppressed_modifiers_cleared(
                comb,
                hid,
                self.suppressed_modifiers,
                self.suppressed_hid_modifiers,
            ) {
                break;
            }
            if std::time::Instant::now() >= deadline {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    }

    fn modifier_flag_for_key(key: &Key) -> CGEventFlags {
        match key {
            &Key::CapsLock => CGEventFlags::CGEventFlagAlphaShift,
            &Key::Shift | &Key::RightShift => CGEventFlags::CGEventFlagShift,
            &Key::Control | &Key::RightControl => CGEventFlags::CGEventFlagControl,
            &Key::Alt | &Key::RightAlt | &Key::Option => CGEventFlags::CGEventFlagAlternate,
            &Key::Meta | &Key::RWin | &Key::Command | &Key::Super | &Key::Windows => {
                CGEventFlags::CGEventFlagCommand
            }
            &Key::NumLock => CGEventFlags::CGEventFlagNumericPad,
            _ => CGEventFlags::CGEventFlagNull,
        }
    }

    ///
    pub fn add_flag(&mut self, key: &Key) {
        self.flags |= Self::modifier_flag_for_key(key);
    }

    /// Remove the modifier flag corresponding to `key` if present.
    pub fn remove_flag(&mut self, key: &Key) {
        let flag = Self::modifier_flag_for_key(key);
        if flag != CGEventFlags::CGEventFlagNull {
            self.flags.remove(flag);
        }
    }

    fn modifier_down_from_flags(flags: u64, key: &Key) -> Option<bool> {
        let (dev_mask, pair_mask, generic_mask, is_left) = match key {
            Key::Shift => (
                NX_DEVICELSHIFTKEYMASK,
                NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK,
                CG_EVENT_FLAG_SHIFT,
                true,
            ),
            Key::RightShift => (
                NX_DEVICERSHIFTKEYMASK,
                NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK,
                CG_EVENT_FLAG_SHIFT,
                false,
            ),
            Key::Control => (
                NX_DEVICELCTLKEYMASK,
                NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK,
                CG_EVENT_FLAG_CONTROL,
                true,
            ),
            Key::RightControl => (
                NX_DEVICERCTLKEYMASK,
                NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK,
                CG_EVENT_FLAG_CONTROL,
                false,
            ),
            Key::Alt | Key::Option => (
                NX_DEVICELALTKEYMASK,
                NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK,
                CG_EVENT_FLAG_ALTERNATE,
                true,
            ),
            Key::RightAlt => (
                NX_DEVICERALTKEYMASK,
                NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK,
                CG_EVENT_FLAG_ALTERNATE,
                false,
            ),
            Key::Meta | Key::Command | Key::Super | Key::Windows => (
                NX_DEVICELCMDKEYMASK,
                NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK,
                CG_EVENT_FLAG_COMMAND,
                true,
            ),
            Key::RWin => (
                NX_DEVICERCMDKEYMASK,
                NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK,
                CG_EVENT_FLAG_COMMAND,
                false,
            ),
            _ => return None,
        };

        if (flags & dev_mask) != 0 {
            Some(true)
        } else if (flags & pair_mask) == 0 && (flags & generic_mask) != 0 {
            Some(is_left)
        } else {
            Some(false)
        }
    }

    /// Queries modifier state from `CombinedSessionState` (includes both HID and
    /// Session-injected events such as `rdev::VirtualInput`).
    pub fn get_combined_modifier_state(&self, key: Key) -> bool {
        const K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION_STATE: i32 = 0;
        let flags =
            unsafe { CGEventSourceFlagsState(K_CG_EVENT_SOURCE_STATE_COMBINED_SESSION_STATE) };
        Self::modifier_down_from_flags(flags, &key).unwrap_or(false)
    }

    // Just check F11 for minimal changes.
    // Since enigo (legacy mode) is deprecated, it is currently in maintenance only.
    fn post(&self, event: CGEvent, keycode: Option<u16>) {
        if keycode == Some(kVK_F11) {
            // Some key events require the flags to work.
            // We can't simply set the flag to `CGEventFlags::CGEventFlagNull`.
            // eg. `F11` requires flags `CGEventFlags::CGEventFlagSecondaryFn | 0x20000000` to work.
            self.post_event(event, false);
        } else {
            // macOS system may use the previous event flag to generate the next event.
            // Only found this issue when locking the screen.
            // When we use enigo to lock the screen, the next mouse event will have the flag
            // `CGEventFlagControl | CGEventFlagCommand | 0x20000000`.
            // The key event will also have the flag `CGEventFlagControl | CGEventFlagCommand | 0x20000000`.
            // Therefore, we need to set the flag to `event.set_flags(self.flags)` to avoid this.
            self.post_event(event, true);
        }
    }

    fn post_event(&self, event: CGEvent, force_flags: bool) {
        self.post_event_at(event, force_flags, CGEventTapLocation::Session);
    }

    fn post_event_at(&self, event: CGEvent, force_flags: bool, tap: CGEventTapLocation) {
        if !self.ignore_flags && (force_flags || self.flags != CGEventFlags::CGEventFlagNull) {
            event.set_flags(self.flags);
        } else if self.suppressed_modifiers != 0 {
            let current = event.get_flags().bits();
            let cleaned = Self::strip_suppressed_modifiers(current, self.suppressed_modifiers);
            if cleaned != current {
                // SAFETY: `cleaned` clears only known modifier bits from `current`,
                // preserving all raw NX_DEVICE* and system bits that `from_bits_truncate`
                // on bitflags 1.x would strip.
                event.set_flags(unsafe { CGEventFlags::from_bits_unchecked(cleaned) });
            }
        }
        event.set_integer_value_field(EventField::EVENT_SOURCE_USER_DATA, ENIGO_INPUT_EXTRA_VALUE);
        event.post(tap);
    }

    unsafe fn post_raw_scroll_event(&self, mouse_ev: *mut MyCGEvent) {
        if mouse_ev.is_null() {
            return;
        }
        if self.suppressed_modifiers != 0 {
            let current = CGEventGetFlags(mouse_ev);
            let cleaned = Self::strip_suppressed_modifiers(current, self.suppressed_modifiers);
            if cleaned != current {
                CGEventSetFlags(mouse_ev, cleaned);
            }
        }
        CGEventSetIntegerValueField(
            mouse_ev,
            EventField::EVENT_SOURCE_USER_DATA,
            ENIGO_INPUT_EXTRA_VALUE,
        );
        CGEventPost(CGEventTapLocation::Session, mouse_ev);
        CFRelease(mouse_ev as *const std::ffi::c_void);
    }
}

impl Default for Enigo {
    fn default() -> Self {
        let mut double_click_interval = 500;
        if let Some(ns_event) = Class::get("NSEvent") {
            let tm: f64 = unsafe { msg_send![ns_event, doubleClickInterval] };
            if tm > 0. {
                double_click_interval = (tm * 1000.) as u32;
                log::info!("double click interval: {}ms", double_click_interval);
            }
        }
        Self {
            // TODO(dustin): return error rather than panic here
            event_source: if let Ok(src) =
                CGEventSource::new(CGEventSourceStateID::CombinedSessionState)
            {
                Some(src)
            } else {
                None
            },
            double_click_interval,
            multiple_click: 1,
            last_click_time: None,
            ignore_flags: false,
            flags: CGEventFlags::CGEventFlagNull,
            suppressed_modifiers: 0,
            suppressed_hid_modifiers: 0,
            char_to_vkey_map: Default::default(),
        }
    }
}

impl MouseControllable for Enigo {
    fn as_any(&self) -> &dyn std::any::Any {
        self
    }

    fn as_mut_any(&mut self) -> &mut dyn std::any::Any {
        self
    }

    fn mouse_move_to(&mut self, x: i32, y: i32) {
        // For absolute movement, we don't set delta values
        // This maintains backward compatibility
        self.mouse_move_to_impl(x, y, None);
    }

    fn mouse_move_relative(&mut self, x: i32, y: i32) {
        let (display_width, display_height) = Self::main_display_size();
        let (current_x, y_inv) = Self::mouse_location_raw_coords();
        let current_y = (display_height as i32) - y_inv;
        // Use saturating arithmetic to prevent overflow/wraparound
        let mut new_x = current_x.saturating_add(x);
        let mut new_y = current_y.saturating_add(y);

        // Define screen center and edge margins for cursor reset
        let center_x = (display_width / 2) as i32;
        let center_y = (display_height / 2) as i32;
        // Margin calculation: 5% of the smaller screen dimension with a minimum of 50px.
        // This provides a comfortable buffer zone to detect when the cursor is approaching
        // screen edges, allowing us to reset it to center before it hits the boundary.
        // This ensures continuous relative mouse movement without getting stuck at edges.
        let margin = (display_width.min(display_height) / 20).max(50) as i32;

        // Check if cursor is approaching screen boundaries
        // Use saturating_sub to prevent negative thresholds on very small displays
        let right = (display_width as i32).saturating_sub(margin);
        let bottom = (display_height as i32).saturating_sub(margin);
        let near_edge = new_x < margin
            || new_x > right
            || new_y < margin
            || new_y > bottom;

        if near_edge {
            // Reset cursor to screen center to allow continuous movement
            // The delta values are still passed correctly for games/apps
            new_x = center_x;
            new_y = center_y;
        }

        // Clamp to screen bounds as a safety measure.
        // Use saturating_sub(1) to ensure coordinates don't exceed the last valid pixel.
        let max_x = (display_width as i32).saturating_sub(1).max(0);
        let max_y = (display_height as i32).saturating_sub(1).max(0);
        new_x = new_x.clamp(0, max_x);
        new_y = new_y.clamp(0, max_y);

        // Pass delta values for relative movement
        // This is critical for browser Pointer Lock API support
        // The delta fields (MOUSE_EVENT_DELTA_X/Y) are used by browsers
        // to calculate movementX/Y in Pointer Lock mode
        self.mouse_move_to_impl(new_x, new_y, Some((x, y)));
    }

    fn mouse_down(&mut self, button: MouseButton) -> crate::ResultType {
        let now = std::time::Instant::now();
        if let Some(t) = self.last_click_time {
            if t.elapsed().as_millis() as u32 <= self.double_click_interval {
                self.multiple_click += 1;
            } else {
                self.multiple_click = 1;
            }
        }
        self.last_click_time = Some(now);
        let (current_x, current_y) = Self::mouse_location();
        let (button, event_type, btn_value) = match button {
            MouseButton::Left => (CGMouseButton::Left, CGEventType::LeftMouseDown, None),
            MouseButton::Middle => (CGMouseButton::Center, CGEventType::OtherMouseDown, None),
            MouseButton::Right => (CGMouseButton::Right, CGEventType::RightMouseDown, None),
            MouseButton::Back => (
                CGMouseButton::Left,
                CGEventType::OtherMouseDown,
                Some(MOUSE_EVENT_BUTTON_NUMBER_BACK),
            ),
            MouseButton::Forward => (
                CGMouseButton::Left,
                CGEventType::OtherMouseDown,
                Some(MOUSE_EVENT_BUTTON_NUMBER_FORWARD),
            ),
            _ => {
                log::info!("Unsupported button {:?}", button);
                return Ok(());
            }
        };
        let dest = CGPoint::new(current_x as f64, current_y as f64);
        if let Some(src) = self.event_source.as_ref() {
            if let Ok(event) = CGEvent::new_mouse_event(src.clone(), event_type, dest, button) {
                if self.multiple_click > 1 {
                    event.set_integer_value_field(
                        EventField::MOUSE_EVENT_CLICK_STATE,
                        self.multiple_click,
                    );
                }
                if let Some(v) = btn_value {
                    event.set_integer_value_field(EventField::MOUSE_EVENT_BUTTON_NUMBER, v);
                }
                self.post(event, None);
            }
        }
        Ok(())
    }

    fn mouse_up(&mut self, button: MouseButton) {
        let (current_x, current_y) = Self::mouse_location();
        let (button, event_type, btn_value) = match button {
            MouseButton::Left => (CGMouseButton::Left, CGEventType::LeftMouseUp, None),
            MouseButton::Middle => (CGMouseButton::Center, CGEventType::OtherMouseUp, None),
            MouseButton::Right => (CGMouseButton::Right, CGEventType::RightMouseUp, None),
            MouseButton::Back => (
                CGMouseButton::Left,
                CGEventType::OtherMouseUp,
                Some(MOUSE_EVENT_BUTTON_NUMBER_BACK),
            ),
            MouseButton::Forward => (
                CGMouseButton::Left,
                CGEventType::OtherMouseUp,
                Some(MOUSE_EVENT_BUTTON_NUMBER_FORWARD),
            ),
            _ => {
                log::info!("Unsupported button {:?}", button);
                return;
            }
        };
        let dest = CGPoint::new(current_x as f64, current_y as f64);
        if let Some(src) = self.event_source.as_ref() {
            if let Ok(event) = CGEvent::new_mouse_event(src.clone(), event_type, dest, button) {
                if self.multiple_click > 1 {
                    event.set_integer_value_field(
                        EventField::MOUSE_EVENT_CLICK_STATE,
                        self.multiple_click,
                    );
                }
                if let Some(v) = btn_value {
                    event.set_integer_value_field(EventField::MOUSE_EVENT_BUTTON_NUMBER, v);
                }
                self.post(event, None);
            }
        }
    }

    fn mouse_click(&mut self, button: MouseButton) {
        self.mouse_down(button).ok();
        self.mouse_up(button);
    }

    fn mouse_scroll_x(&mut self, length: i32) {
        let mut scroll_direction = -1; // 1 left -1 right;
        let mut length = length;

        if length < 0 {
            length *= -1;
            scroll_direction *= -1;
        }

        if let Some(src) = self.event_source.as_ref() {
            for _ in 0..length {
                unsafe {
                    let mouse_ev = CGEventCreateScrollWheelEvent(
                        &src,
                        ScrollUnit::Line,
                        2, // CGWheelCount 1 = y 2 = xy 3 = xyz
                        0,
                        scroll_direction,
                    );
                    self.post_raw_scroll_event(mouse_ev);
                }
            }
        }
    }

    fn mouse_scroll_y(&mut self, length: i32) {
        let mut scroll_direction = -1; // 1 left -1 right;
        let mut length = length;

        if length < 0 {
            length *= -1;
            scroll_direction *= -1;
        }

        if let Some(src) = self.event_source.as_ref() {
            for _ in 0..length {
                unsafe {
                    let mouse_ev = CGEventCreateScrollWheelEvent(
                        &src,
                        ScrollUnit::Line,
                        1, // CGWheelCount 1 = y 2 = xy 3 = xyz
                        scroll_direction,
                    );
                    self.post_raw_scroll_event(mouse_ev);
                }
            }
        }
    }
}

// https://stackoverflow.
// com/questions/1918841/how-to-convert-ascii-character-to-cgkeycode

impl KeyboardControllable for Enigo {
    fn as_any(&self) -> &dyn std::any::Any {
        self
    }

    fn as_mut_any(&mut self) -> &mut dyn std::any::Any {
        self
    }

    fn key_sequence(&mut self, sequence: &str) {
        // NOTE(dustin): This is a fix for issue https://github.com/enigo-rs/enigo/issues/68
        // TODO(dustin): This could be improved by aggregating 20 bytes worth of graphemes at a time
        // but i am unsure what would happen for grapheme clusters greater than 20 bytes ...
        use unicode_segmentation::UnicodeSegmentation;
        let clusters = UnicodeSegmentation::graphemes(sequence, true).collect::<Vec<&str>>();
        for cluster in clusters {
            if let Some(src) = self.event_source.as_ref() {
                if let Ok(event) = CGEvent::new_keyboard_event(src.clone(), 0, true) {
                    event.set_string(cluster);
                    self.post(event, None);
                    if let Ok(event_up) = CGEvent::new_keyboard_event(src.clone(), 0, false) {
                        event_up.set_string(cluster);
                        self.post(event_up, None);
                    }
                } else {
                    hbb_common::throttled_log!(
                        KEYBOARD_ERROR_LOG_INTERVAL,
                        error,
                        "Failed to inject macOS Enigo key-sequence: could not create keyboard event"
                    );
                }
            } else {
                hbb_common::throttled_log!(
                    KEYBOARD_ERROR_LOG_INTERVAL,
                    error,
                    "Failed to inject macOS Enigo key-sequence: event source is not initialized"
                );
            }
        }
    }

    fn key_click(&mut self, key: Key) {
        let keycode = self.key_to_keycode(key);
        if keycode == u16::MAX {
            hbb_common::throttled_log!(
                KEYBOARD_ERROR_LOG_INTERVAL,
                error,
                "Failed to inject macOS Enigo key-click: keycode mapping is unavailable"
            );
            return;
        }

        if let Some(src) = self.event_source.as_ref() {
            if let Ok(event) = CGEvent::new_keyboard_event(src.clone(), keycode, true) {
                self.post(event, Some(keycode));
            } else {
                hbb_common::throttled_log!(
                    KEYBOARD_ERROR_LOG_INTERVAL,
                    error,
                    "Failed to inject macOS Enigo key-down in key-click: could not create keyboard event"
                );
            }

            if let Ok(event) = CGEvent::new_keyboard_event(src.clone(), keycode, false) {
                self.post(event, Some(keycode));
            } else {
                hbb_common::throttled_log!(
                    KEYBOARD_ERROR_LOG_INTERVAL,
                    error,
                    "Failed to inject macOS Enigo key-up in key-click: could not create keyboard event"
                );
            }
        } else {
            hbb_common::throttled_log!(
                KEYBOARD_ERROR_LOG_INTERVAL,
                error,
                "Failed to inject macOS Enigo key-click: event source is not initialized"
            );
        }
    }

    fn key_down(&mut self, key: Key) -> crate::ResultType {
        let dev_mask = Self::modifier_device_mask(&key);
        if dev_mask != 0 {
            self.suppressed_modifiers &= !dev_mask;
            self.suppressed_hid_modifiers &= !dev_mask;
        }
        let code = self.key_to_keycode(key);
        if code == u16::MAX {
            return Err("".into());
        }
        if let Some(src) = self.event_source.as_ref() {
            if let Ok(event) = CGEvent::new_keyboard_event(src.clone(), code, true) {
                self.post(event, Some(code));
            }
        }
        Ok(())
    }

    fn key_up(&mut self, key: Key) {
        // Clear the modifier flag before posting key-up so WindowServer never
        // receives a modifier release event still stamped with that modifier.
        self.remove_flag(&key);
        let dev_mask = Self::modifier_device_mask(&key);
        let hid_was_down = if dev_mask != 0 {
            const K_CG_EVENT_SOURCE_STATE_HID_SYSTEM_STATE: i32 = 1;
            let hid = unsafe { CGEventSourceFlagsState(K_CG_EVENT_SOURCE_STATE_HID_SYSTEM_STATE) };
            Self::modifier_down_from_flags(hid, &key) == Some(true)
        } else {
            false
        };
        let code = self.key_to_keycode(key);
        if code == u16::MAX {
            hbb_common::throttled_log!(
                KEYBOARD_ERROR_LOG_INTERVAL,
                error,
                "Cannot map macOS Enigo key-up to a keycode"
            );
            return;
        }
        if let Some(src) = self.event_source.as_ref() {
            if let Ok(event) = CGEvent::new_keyboard_event(src.clone(), code, false) {
                if dev_mask != 0 {
                    self.suppressed_modifiers |= dev_mask;
                }
                self.post(event, Some(code));
            } else {
                hbb_common::throttled_log!(
                    KEYBOARD_ERROR_LOG_INTERVAL,
                    error,
                    "Failed to inject macOS Enigo key-up: could not create keyboard event"
                );
            }
            // If a modifier was stuck in HIDSystemState (e.g. from physical input
            // or lock-screen unlock), also emit a HID-level release so it clears.
            if hid_was_down {
                if let Ok(hid_event) = CGEvent::new_keyboard_event(src.clone(), code, false) {
                    self.suppressed_hid_modifiers |= dev_mask;
                    self.post_event_at(hid_event, true, CGEventTapLocation::HID);
                }
            }
        } else {
            hbb_common::throttled_log!(
                KEYBOARD_ERROR_LOG_INTERVAL,
                error,
                "Failed to inject macOS Enigo key-up: event source is not initialized"
            );
        }
    }

    fn get_key_state(&mut self, key: Key) -> bool {
        let flags = unsafe { CGEventSourceFlagsState(1) };
        if let Some(down) = Self::modifier_down_from_flags(flags, &key) {
            return down;
        }
        let keycode = self.key_to_keycode(key);
        if keycode == u16::MAX {
            return false;
        }
        unsafe { CGEventSourceKeyState(1, keycode) }
    }
}

impl Enigo {
    fn pressed_buttons() -> usize {
        if let Some(ns_event) = Class::get("NSEvent") {
            unsafe { msg_send![ns_event, pressedMouseButtons] }
        } else {
            0
        }
    }

    /// Internal implementation for mouse movement with optional delta values.
    ///
    /// The `delta` parameter is crucial for browser Pointer Lock API support.
    /// When a browser enters Pointer Lock mode, it reads mouse delta values
    /// (MOUSE_EVENT_DELTA_X/Y) directly from CGEvent to calculate movementX/Y.
    /// Without setting these fields, the browser sees zero movement.
    fn mouse_move_to_impl(&mut self, x: i32, y: i32, delta: Option<(i32, i32)>) {
        let pressed = Self::pressed_buttons();

        // Determine event type and corresponding mouse button based on pressed buttons.
        // The CGMouseButton must match the event type for drag events.
        let (event_type, button) = if pressed & 1 > 0 {
            (CGEventType::LeftMouseDragged, CGMouseButton::Left)
        } else if pressed & 2 > 0 {
            (CGEventType::RightMouseDragged, CGMouseButton::Right)
        } else if pressed & 4 > 0 {
            (CGEventType::OtherMouseDragged, CGMouseButton::Center)
        } else {
            (CGEventType::MouseMoved, CGMouseButton::Left) // Button doesn't matter for MouseMoved
        };

        let dest = CGPoint::new(x as f64, y as f64);
        if let Some(src) = self.event_source.as_ref() {
            if let Ok(event) =
                CGEvent::new_mouse_event(src.clone(), event_type, dest, button)
            {
                // Set delta fields for relative mouse movement
                // This is essential for Pointer Lock API in browsers
                if let Some((dx, dy)) = delta {
                    event.set_integer_value_field(EventField::MOUSE_EVENT_DELTA_X, dx as i64);
                    event.set_integer_value_field(EventField::MOUSE_EVENT_DELTA_Y, dy as i64);
                }
                self.post(event, None);
            }
        }
    }

    /// Fetches the `(width, height)` in pixels of the main display
    pub fn main_display_size() -> (usize, usize) {
        let display_id = unsafe { CGMainDisplayID() };
        let width = unsafe { CGDisplayPixelsWide(display_id) };
        let height = unsafe { CGDisplayPixelsHigh(display_id) };
        (width, height)
    }

    /// Returns the current mouse location in Cocoa coordinates which have Y
    /// inverted from the Carbon coordinates used in the rest of the API.
    /// This function exists so that mouse_move_relative only has to fetch
    /// the screen size once.
    fn mouse_location_raw_coords() -> (i32, i32) {
        if let Some(ns_event) = Class::get("NSEvent") {
            let pt: NSPoint = unsafe { msg_send![ns_event, mouseLocation] };
            (pt.x as i32, pt.y as i32)
        } else {
            (0, 0)
        }
    }

    /// The mouse coordinates in points, only works on the main display
    pub fn mouse_location() -> (i32, i32) {
        let (x, y_inv) = Self::mouse_location_raw_coords();
        let (_, display_height) = Self::main_display_size();
        (x, (display_height as i32) - y_inv)
    }

    fn key_to_keycode(&mut self, key: Key) -> CGKeyCode {
        #[allow(deprecated)]
        // I mean duh, we still need to support deprecated keys until they're removed
        match key {
            Key::Alt => kVK_Option,
            Key::Backspace => kVK_Delete,
            Key::CapsLock => kVK_CapsLock,
            Key::Control => kVK_Control,
            Key::Delete => kVK_ForwardDelete,
            Key::DownArrow => kVK_DownArrow,
            Key::End => kVK_End,
            Key::Escape => kVK_Escape,
            Key::F1 => kVK_F1,
            Key::F10 => kVK_F10,
            Key::F11 => kVK_F11,
            Key::F12 => kVK_F12,
            Key::F2 => kVK_F2,
            Key::F3 => kVK_F3,
            Key::F4 => kVK_F4,
            Key::F5 => kVK_F5,
            Key::F6 => kVK_F6,
            Key::F7 => kVK_F7,
            Key::F8 => kVK_F8,
            Key::F9 => kVK_F9,
            Key::Home => kVK_Home,
            Key::LeftArrow => kVK_LeftArrow,
            Key::Option => kVK_Option,
            Key::PageDown => kVK_PageDown,
            Key::PageUp => kVK_PageUp,
            Key::Return => kVK_Return,
            Key::RightArrow => kVK_RightArrow,
            Key::Shift => kVK_Shift,
            Key::Space => kVK_Space,
            Key::Tab => kVK_Tab,
            Key::UpArrow => kVK_UpArrow,
            Key::Numpad0 => kVK_ANSI_Keypad0,
            Key::Numpad1 => kVK_ANSI_Keypad1,
            Key::Numpad2 => kVK_ANSI_Keypad2,
            Key::Numpad3 => kVK_ANSI_Keypad3,
            Key::Numpad4 => kVK_ANSI_Keypad4,
            Key::Numpad5 => kVK_ANSI_Keypad5,
            Key::Numpad6 => kVK_ANSI_Keypad6,
            Key::Numpad7 => kVK_ANSI_Keypad7,
            Key::Numpad8 => kVK_ANSI_Keypad8,
            Key::Numpad9 => kVK_ANSI_Keypad9,
            Key::Mute => kVK_Mute,
            Key::VolumeDown => kVK_VolumeDown,
            Key::VolumeUp => kVK_VolumeUp,
            Key::Help | Key::Insert => kVK_Help,
            Key::Snapshot => kVK_F13,
            Key::Scroll => kVK_F14,
            Key::Pause => kVK_F15,
            Key::Apps => kVK_Context_Menu,
            Key::Clear => kVK_ANSI_KeypadClear,
            Key::Decimal => kVK_ANSI_KeypadDecimal,
            Key::Multiply => kVK_ANSI_KeypadMultiply,
            Key::Add => kVK_ANSI_KeypadPlus,
            Key::Divide => kVK_ANSI_KeypadDivide,
            Key::NumpadEnter => kVK_ANSI_KeypadEnter,
            Key::Subtract => kVK_ANSI_KeypadMinus,
            Key::Equals => kVK_ANSI_KeypadEquals,
            Key::NumLock => kVK_ANSI_KeypadClear,
            Key::RWin => kVK_RIGHT_COMMAND,
            Key::RightShift => kVK_RightShift,
            Key::RightControl => kVK_RightControl,
            Key::RightAlt => kVK_RightOption,

            Key::Raw(raw_keycode) => raw_keycode,
            Key::Layout(c) => self.map_key_board(c),

            Key::Super | Key::Command | Key::Windows | Key::Meta => kVK_Command,
            _ => u16::MAX,
        }
    }

    #[inline]
    fn map_key_board(&mut self, ch: char) -> CGKeyCode {
        // no idea why below char not working with shift, https://github.com/rustdesk/rustdesk/issues/406#issuecomment-1145157327
        // seems related to numpad char
        if ch == '-' || ch == '=' || ch == '.' || ch == '/' || (ch >= '0' && ch <= '9') {
            return self.map_key_board_en(ch);
        }
        let mut code = u16::MAX;
        unsafe {
            let (keyboard, layout) = get_layout();
            if !keyboard.is_null() && !layout.is_null() {
                let name_ref = TISGetInputSourceProperty(keyboard, kTISPropertyInputSourceID);
                if !name_ref.is_null() {
                    let name = get_string(name_ref as _);
                    if let Some(name) = name {
                        if let Some(m) = self.char_to_vkey_map.get(&name) {
                            code = *m.get(&ch).unwrap_or(&u16::MAX);
                        } else {
                            let m = get_map(&name, layout);
                            code = *m.get(&ch).unwrap_or(&u16::MAX);
                            self.char_to_vkey_map.insert(name.clone(), m);
                        }
                    }
                }
            }
            if !keyboard.is_null() {
                CFRelease(keyboard);
            }
        }
        if code != u16::MAX {
            return code;
        }
        self.map_key_board_en(ch)
    }

    #[inline]
    fn map_key_board_en(&mut self, ch: char) -> CGKeyCode {
        match ch {
            'a' => kVK_ANSI_A,
            'b' => kVK_ANSI_B,
            'c' => kVK_ANSI_C,
            'd' => kVK_ANSI_D,
            'e' => kVK_ANSI_E,
            'f' => kVK_ANSI_F,
            'g' => kVK_ANSI_G,
            'h' => kVK_ANSI_H,
            'i' => kVK_ANSI_I,
            'j' => kVK_ANSI_J,
            'k' => kVK_ANSI_K,
            'l' => kVK_ANSI_L,
            'm' => kVK_ANSI_M,
            'n' => kVK_ANSI_N,
            'o' => kVK_ANSI_O,
            'p' => kVK_ANSI_P,
            'q' => kVK_ANSI_Q,
            'r' => kVK_ANSI_R,
            's' => kVK_ANSI_S,
            't' => kVK_ANSI_T,
            'u' => kVK_ANSI_U,
            'v' => kVK_ANSI_V,
            'w' => kVK_ANSI_W,
            'x' => kVK_ANSI_X,
            'y' => kVK_ANSI_Y,
            'z' => kVK_ANSI_Z,
            '0' => kVK_ANSI_0,
            '1' => kVK_ANSI_1,
            '2' => kVK_ANSI_2,
            '3' => kVK_ANSI_3,
            '4' => kVK_ANSI_4,
            '5' => kVK_ANSI_5,
            '6' => kVK_ANSI_6,
            '7' => kVK_ANSI_7,
            '8' => kVK_ANSI_8,
            '9' => kVK_ANSI_9,
            '-' => kVK_ANSI_Minus,
            '=' => kVK_ANSI_Equal,
            '[' => kVK_ANSI_LeftBracket,
            ']' => kVK_ANSI_RightBracket,
            '\\' => kVK_ANSI_Backslash,
            ';' => kVK_ANSI_Semicolon,
            '\'' => kVK_ANSI_Quote,
            ',' => kVK_ANSI_Comma,
            '.' => kVK_ANSI_Period,
            '/' => kVK_ANSI_Slash,
            '`' => kVK_ANSI_Grave,
            _ => u16::MAX,
        }
    }

    #[inline]
    fn mouse_scroll_impl(&mut self, length: i32, is_track_pad: bool, is_horizontal: bool) {
        let mut scroll_direction = -1; // 1 left -1 right;
        let mut length = length;

        if length < 0 {
            length *= -1;
            scroll_direction *= -1;
        }

        if let Some(src) = self.event_source.as_ref() {
            for _ in 0..length {
                unsafe {
                    let units = if is_track_pad {
                        ScrollUnit::Pixel
                    } else {
                        ScrollUnit::Line
                    };
                    let mouse_ev = if is_horizontal {
                        CGEventCreateScrollWheelEvent(
                            &src,
                            units,
                            2, // CGWheelCount 1 = y 2 = xy 3 = xyz
                            0,
                            scroll_direction,
                        )
                    } else {
                        CGEventCreateScrollWheelEvent(
                            &src,
                            units,
                            1, // CGWheelCount 1 = y 2 = xy 3 = xyz
                            scroll_direction,
                        )
                    };
                    self.post_raw_scroll_event(mouse_ev);
                }
            }
        }
    }

    /// handle scroll vertically
    pub fn mouse_scroll_y(&mut self, length: i32, is_track_pad: bool) {
        self.mouse_scroll_impl(length, is_track_pad, false)
    }

    /// handle scroll horizontally
    pub fn mouse_scroll_x(&mut self, length: i32, is_track_pad: bool) {
        self.mouse_scroll_impl(length, is_track_pad, true)
    }
}

#[inline]
unsafe fn get_string(cf_string: CFStringRef) -> Option<String> {
    if !cf_string.is_null() {
        let mut buf: [i8; 255] = [0; 255];
        let success = CFStringGetCString(
            cf_string,
            buf.as_mut_ptr(),
            buf.len() as _,
            kCFStringEncodingUTF8,
        );
        if success != 0 {
            let name: &CStr = CStr::from_ptr(buf.as_ptr());
            if let Ok(name) = name.to_str() {
                return Some(name.to_string());
            }
        }
    }
    None
}

#[inline]
unsafe fn get_layout() -> (TISInputSourceRef, *const u8) {
    let mut keyboard = TISCopyCurrentKeyboardInputSource();
    let mut layout = null_mut();
    if !keyboard.is_null() {
        layout = TISGetInputSourceProperty(keyboard, kTISPropertyUnicodeKeyLayoutData);
    }
    if layout.is_null() {
        if !keyboard.is_null() {
            CFRelease(keyboard);
        }
        // https://github.com/microsoft/vscode/issues/23833
        keyboard = TISCopyCurrentKeyboardLayoutInputSource();
        if !keyboard.is_null() {
            layout = TISGetInputSourceProperty(keyboard, kTISPropertyUnicodeKeyLayoutData);
        }
    }
    if layout.is_null() {
        if !keyboard.is_null() {
            CFRelease(keyboard);
        }
        keyboard = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
        if !keyboard.is_null() {
            layout = TISGetInputSourceProperty(keyboard, kTISPropertyUnicodeKeyLayoutData);
        }
    }
    if layout.is_null() {
        if !keyboard.is_null() {
            CFRelease(keyboard);
        }
        return (null_mut(), null_mut());
    }
    let layout_ptr = CFDataGetBytePtr(layout as _);
    if layout_ptr.is_null() {
        if !keyboard.is_null() {
            CFRelease(keyboard);
        }
        return (null_mut(), null_mut());
    }
    (keyboard, layout_ptr)
}

#[inline]
fn get_map(name: &str, layout: *const u8) -> Map<char, CGKeyCode> {
    log::info!("Create keyboard map for {}", name);
    let mut keys_down: u32 = 0;
    let mut map = Map::new();
    for keycode in 0..128 {
        let mut buff = [0_u16; BUF_LEN];
        let kb_type = unsafe { LMGetKbdType() };
        let mut length: UniCharCount = 0;
        let _retval = unsafe {
            UCKeyTranslate(
                layout,
                keycode,
                kUCKeyActionDisplay as _,
                0,
                kb_type as _,
                kUCKeyTranslateDeadKeysBit as _,
                &mut keys_down,
                BUF_LEN,
                &mut length,
                &mut buff,
            )
        };
        if length > 0 {
            if let Ok(str) = String::from_utf16(&buff[..length]) {
                if let Some(chr) = str.chars().next() {
                    map.insert(chr, keycode as _);
                }
            }
        }
    }
    map
}
unsafe impl Send for Enigo {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remove_flag_clears_only_target_modifier() {
        let mut flags = CGEventFlags::CGEventFlagControl | CGEventFlags::CGEventFlagShift;
        let ctrl_flag = Enigo::modifier_flag_for_key(&Key::Control);
        assert_eq!(ctrl_flag, CGEventFlags::CGEventFlagControl);
        flags.remove(ctrl_flag);
        assert_eq!(flags, CGEventFlags::CGEventFlagShift);

        let rshift_flag = Enigo::modifier_flag_for_key(&Key::RightShift);
        assert_eq!(rshift_flag, CGEventFlags::CGEventFlagShift);
        flags.remove(rshift_flag);
        assert_eq!(flags, CGEventFlags::CGEventFlagNull);

        assert_eq!(
            Enigo::modifier_flag_for_key(&Key::Layout('c')),
            CGEventFlags::CGEventFlagNull
        );
    }

    #[test]
    fn modifier_down_from_flags_handles_all_left_and_right_modifiers() {
        assert_eq!(Enigo::modifier_down_from_flags(0x2000_0000, &Key::RightShift), Some(false));
        assert_eq!(Enigo::modifier_down_from_flags(0x2002_0004, &Key::RightShift), Some(true));
        assert_eq!(Enigo::modifier_down_from_flags(0x2002_0004, &Key::Shift), Some(false));
        assert_eq!(Enigo::modifier_down_from_flags(0x2004_2000, &Key::RightControl), Some(true));
        assert_eq!(Enigo::modifier_down_from_flags(0x2004_2000, &Key::Control), Some(false));
        assert_eq!(Enigo::modifier_down_from_flags(0x2008_0040, &Key::RightAlt), Some(true));
        assert_eq!(Enigo::modifier_down_from_flags(0x2008_0040, &Key::Alt), Some(false));
        assert_eq!(Enigo::modifier_down_from_flags(0x2010_0010, &Key::RWin), Some(true));
        assert_eq!(Enigo::modifier_down_from_flags(0x2010_0010, &Key::Meta), Some(false));

        // Generic flag without device bits reports on left side only to avoid double release.
        assert_eq!(Enigo::modifier_down_from_flags(0x2002_0000, &Key::Shift), Some(true));
        assert_eq!(Enigo::modifier_down_from_flags(0x2002_0000, &Key::RightShift), Some(false));
        assert_eq!(Enigo::modifier_down_from_flags(0x2002_0004, &Key::Return), None);
    }

    #[test]
    fn macos_key_to_keycode_fixes_volume_and_missing_control_keys() {
        let mut en = Enigo {
            event_source: None,
            double_click_interval: 500,
            last_click_time: None,
            multiple_click: 1,
            ignore_flags: false,
            flags: CGEventFlags::CGEventFlagNull,
            suppressed_modifiers: 0,
            suppressed_hid_modifiers: 0,
            char_to_vkey_map: Map::new(),
        };
        assert_eq!(en.key_to_keycode(Key::VolumeUp), kVK_VolumeUp);
        assert_eq!(en.key_to_keycode(Key::VolumeDown), kVK_VolumeDown);
        assert_eq!(en.key_to_keycode(Key::Insert), kVK_Help);
        assert_eq!(en.key_to_keycode(Key::Scroll), kVK_F14);
        assert_eq!(en.key_to_keycode(Key::Pause), kVK_F15);
        assert_eq!(en.key_to_keycode(Key::Apps), kVK_Context_Menu);
    }

    #[test]
    fn strip_suppressed_modifiers_clears_released_keys_and_preserves_other_sides() {
        // Releasing stuck Left Command clears both device bit and generic Command flag.
        assert_eq!(
            Enigo::strip_suppressed_modifiers(0x2010_0008, Enigo::modifier_device_mask(&Key::Meta)),
            0x2000_0000
        );
        // Releasing Left Command while Right Shift is legitimately held preserves Right Shift.
        assert_eq!(
            Enigo::strip_suppressed_modifiers(0x2012_000C, Enigo::modifier_device_mask(&Key::Meta)),
            0x2002_0004
        );
        // Releasing Left Shift while Right Shift stays held keeps generic Shift + Right Shift bit.
        assert_eq!(
            Enigo::strip_suppressed_modifiers(
                0x2002_0006,
                Enigo::modifier_device_mask(&Key::Shift)
            ),
            0x2002_0004
        );
        // Releasing multiple stuck modifiers simultaneously (Shift + Command) clears both.
        let both =
            Enigo::modifier_device_mask(&Key::Shift) | Enigo::modifier_device_mask(&Key::Meta);
        assert_eq!(Enigo::strip_suppressed_modifiers(0x2012_000A, both), 0x2000_0000);
        // Generic-only Command flag without device bits is still cleared when Meta is suppressed.
        assert_eq!(
            Enigo::strip_suppressed_modifiers(0x2010_0000, Enigo::modifier_device_mask(&Key::Meta)),
            0x2000_0000
        );
    }

    #[test]
    fn macos_modifier_key_from_keycode_covers_all_eight_modifiers() {
        assert_eq!(Enigo::macos_modifier_key_from_keycode(kVK_Shift), Some(Key::Shift));
        assert_eq!(
            Enigo::macos_modifier_key_from_keycode(kVK_RightShift),
            Some(Key::RightShift)
        );
        assert_eq!(
            Enigo::macos_modifier_key_from_keycode(kVK_Control),
            Some(Key::Control)
        );
        assert_eq!(
            Enigo::macos_modifier_key_from_keycode(kVK_RightControl),
            Some(Key::RightControl)
        );
        assert_eq!(Enigo::macos_modifier_key_from_keycode(kVK_Option), Some(Key::Alt));
        assert_eq!(
            Enigo::macos_modifier_key_from_keycode(kVK_RightOption),
            Some(Key::RightAlt)
        );
        assert_eq!(Enigo::macos_modifier_key_from_keycode(kVK_Command), Some(Key::Meta));
        assert_eq!(
            Enigo::macos_modifier_key_from_keycode(kVK_RIGHT_COMMAND),
            Some(Key::RWin)
        );
        assert_eq!(Enigo::macos_modifier_key_from_keycode(kVK_ANSI_A), None);
    }

    #[test]
    fn session_modifier_settle_and_suppression_checks_match_session_tap_semantics() {
        // Session-tap Control press updates CombinedSessionState while HIDSystemState stays clear.
        assert!(Enigo::modifier_settled_for_session(
            0x2004_0001,
            &Key::Control,
            true
        ));
        assert!(!Enigo::modifier_settled_for_session(
            0x2000_0000,
            &Key::Control,
            true
        ));
        assert!(Enigo::modifier_settled_for_session(
            0x2000_0000,
            &Key::Control,
            false
        ));

        let lctrl = Enigo::modifier_device_mask(&Key::Control);
        let lcmd = Enigo::modifier_device_mask(&Key::Meta);
        // Normal Session-only release only waits for CombinedSessionState to clear.
        assert!(Enigo::suppressed_modifiers_cleared(
            0x2000_0000,
            0x2004_0001,
            lctrl,
            0
        ));
        assert!(!Enigo::suppressed_modifiers_cleared(
            0x2004_0001,
            0x2000_0000,
            lctrl,
            0
        ));
        // When a stuck HID-layer modifier was also released, both states must clear.
        assert!(!Enigo::suppressed_modifiers_cleared(
            0x2000_0000,
            0x2010_0008,
            lcmd,
            lcmd
        ));
        assert!(Enigo::suppressed_modifiers_cleared(
            0x2000_0000,
            0x2000_0000,
            lcmd,
            lcmd
        ));
    }
}

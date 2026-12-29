use crate::{
    common::{get_supported_keyboard_modes, is_keyboard_mode_supported},
    input::{
        MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT, MOUSE_TYPE_DOWN, MOUSE_TYPE_MASK,
        MOUSE_TYPE_TRACKPAD, MOUSE_TYPE_UP, MOUSE_TYPE_WHEEL,
    },
    ui_interface::use_texture_render,
};
use async_trait::async_trait;
#[cfg(all(target_os = "windows", not(feature = "flutter")))]
use base::config::keys;
#[cfg(not(feature = "flutter"))]
use base::fs;
use base::message_proto::*;
#[cfg(feature = "flutter")]
use bytes::Bytes;
use hbb_common::{
    allow_err,
    config::{Config, LocalConfig, PeerConfig},
    get_version_number, log,
    rendezvous_proto::ConnType,
    tokio::{
        self,
        sync::mpsc,
        time::{Duration as TokioDuration, Instant},
    },
    whoami, SessionID, Stream,
};
use rdev::{Event, EventType::*, KeyCode};
#[cfg(all(feature = "vram", feature = "flutter"))]
use std::ffi::c_void;
use std::{
    collections::HashMap,
    ops::{Deref, DerefMut},
    str::FromStr,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, Mutex, RwLock,
    },
    time::SystemTime,
};
use uuid::Uuid;

use crate::client::io_loop::Remote;
use crate::client::{
    check_if_retry, handle_hash, handle_login_error, handle_login_from_ui, handle_test_delay,
    input_os_password, send_mouse, send_pointer_device_event, FileManager, Key, LoginConfigHandler,
    QualityStatus, KEY_MAP,
};
#[cfg(not(any(target_os = "android", target_os = "ios")))]
use crate::common::GrabState;
use crate::keyboard;
use crate::{client::Data, client::Interface};

#[cfg(any(target_os = "android", target_os = "ios", test))]
#[path = "platform/mobile_wheel.rs"]
mod mobile_wheel;

const CHANGE_RESOLUTION_VALID_TIMEOUT_SECS: u64 = 15;

#[cfg(any(target_os = "android", target_os = "ios", feature = "flutter"))]
pub const SESSION_COMMON_KEY_SYNC_CLIPBOARD_TEXT: &str = "sync-clipboard-text";
#[cfg(any(target_os = "android", target_os = "ios", feature = "flutter"))]
pub const SESSION_COMMON_KEY_IS_TEXT_CLIPBOARD_READY: &str = "is_text_clipboard_ready";
#[cfg(any(target_os = "android", target_os = "ios", feature = "flutter"))]
pub const SESSION_COMMON_KEY_TEXT_CLIPBOARD_SENT_SEQ: &str = "text_clipboard_sent_seq";
pub const SESSION_COMMON_KEY_CAN_SILENT_HANDOVER_RECONNECT: &str =
    "can_silent_handover_reconnect";
pub const MAX_MOBILE_TEXT_CLIPBOARD_BYTES: usize = 800 * 1024;

pub fn is_peer_support_multi_clipboard(peer_version: &str, peer_platform: &str) -> bool {
    if get_version_number(peer_version) < get_version_number("1.3.0") {
        return false;
    }
    if ["", &whoami::Platform::Ios.to_string()].contains(&peer_platform) {
        return false;
    }
    if "Android" == peer_platform && get_version_number(peer_version) < get_version_number("1.3.3")
    {
        return false;
    }
    true
}

pub fn build_text_clipboard_message(
    text: String,
    peer_version: &str,
    peer_platform: &str,
) -> Option<Message> {
    if text.is_empty() || text.len() > MAX_MOBILE_TEXT_CLIPBOARD_BYTES {
        return None;
    }
    let compressed = hbb_common::compress::compress(text.as_bytes());
    let compress = compressed.len() < text.len();
    let content = if compress {
        compressed
    } else {
        text.into_bytes()
    };
    let cb = Clipboard {
        compress,
        content: content.into(),
        format: ClipboardFormat::Text.into(),
        ..Default::default()
    };
    let mut msg = Message::new();
    if is_peer_support_multi_clipboard(peer_version, peer_platform) {
        msg.set_multi_clipboards(MultiClipboards {
            clipboards: vec![cb],
            ..Default::default()
        });
    } else {
        msg.set_clipboard(cb);
    }
    Some(msg)
}

#[derive(Clone, Default)]
pub struct Session<T: InvokeUiSession> {
    pub password: String,
    pub args: Vec<String>,
    pub lc: Arc<RwLock<LoginConfigHandler>>,
    pub sender: Arc<RwLock<Option<mpsc::UnboundedSender<Data>>>>,
    pub thread: Arc<Mutex<Option<std::thread::JoinHandle<()>>>>,
    pub ui_handler: T,
    pub server_keyboard_enabled: Arc<RwLock<bool>>,
    pub server_file_transfer_enabled: Arc<RwLock<bool>>,
    pub server_clipboard_enabled: Arc<RwLock<bool>>,
    pub last_change_display: Arc<Mutex<ChangeDisplayRecord>>,
    pub connection_round_state: Arc<Mutex<ConnectionRoundState>>,
    pub printer_names: Arc<RwLock<HashMap<i32, String>>>,
    // Indicate whether the session is reconnected.
    // Used to auto start file transfer after reconnection.
    pub reconnect_count: Arc<AtomicUsize>,
    pub text_clipboard_sent_seq: Arc<AtomicUsize>,
    pub last_audit_note: Arc<Mutex<String>>,
    pub audit_guid: Arc<Mutex<String>>,
    // Every cursor shape as the peer sent it, compressed, by the id the UI knows it by. The
    // peer sends a shape once, and a window asks for it whenever it has to draw it again.
    #[cfg(feature = "flutter")]
    pub cursor_shapes: Arc<RwLock<HashMap<u64, CursorData>>>,
}

#[derive(Clone)]
pub struct SessionPermissionConfig {
    pub lc: Arc<RwLock<LoginConfigHandler>>,
    pub server_keyboard_enabled: Arc<RwLock<bool>>,
    pub server_file_transfer_enabled: Arc<RwLock<bool>>,
    pub server_clipboard_enabled: Arc<RwLock<bool>>,
}

pub struct ChangeDisplayRecord {
    time: Instant,
    display: i32,
    width: i32,
    height: i32,
}

enum ConnectionState {
    Connecting,
    Connected,
    Disconnected,
}

/// ConnectionRoundState is used to control the reconnecting logic.
pub struct ConnectionRoundState {
    round: u32,
    state: ConnectionState,
    logged_in: bool,
    silent_handover_eligible: bool,
    closed: bool,
}

impl ConnectionRoundState {
    pub fn new_round(&mut self) -> u32 {
        self.round += 1;
        self.state = ConnectionState::Connecting;
        self.logged_in = false;
        self.silent_handover_eligible = false;
        self.round
    }

    pub fn set_connected(&mut self, round: u32) -> bool {
        if self.closed || self.is_round_gt(round) {
            false
        } else {
            self.state = ConnectionState::Connected;
            true
        }
    }

    pub fn set_logged_in(&mut self, round: u32) -> bool {
        if self.closed || self.is_round_gt(round) || !self.is_connected() {
            false
        } else {
            self.logged_in = true;
            true
        }
    }

    pub fn set_silent_handover_eligible(&mut self, round: u32, eligible: bool) -> bool {
        if self.closed || self.is_round_gt(round) || !self.is_connected() || !self.logged_in {
            false
        } else {
            self.silent_handover_eligible = eligible;
            true
        }
    }

    pub fn is_logged_in(&self) -> bool {
        !self.closed && self.is_connected() && self.logged_in
    }

    pub fn is_silent_handover_eligible(&self) -> bool {
        self.is_logged_in() && self.silent_handover_eligible
    }

    pub fn is_round_gt(&self, round: u32) -> bool {
        if round == u32::MAX && self.round == 0 {
            true
        } else {
            round < self.round
        }
    }

    pub fn set_disconnected(&mut self, round: u32) -> bool {
        if self.is_round_gt(round) {
            false
        } else {
            self.state = ConnectionState::Disconnected;
            self.logged_in = false;
            self.silent_handover_eligible = false;
            true
        }
    }

    pub fn is_connected(&self) -> bool {
        matches!(self.state, ConnectionState::Connected)
    }

    pub fn current_round(&self) -> u32 {
        self.round
    }

    pub fn mark_closed(&mut self) {
        self.closed = true;
        self.logged_in = false;
        self.silent_handover_eligible = false;
    }

    pub fn is_closed(&self) -> bool {
        self.closed
    }
}

impl Default for ConnectionRoundState {
    fn default() -> Self {
        Self {
            round: 0,
            state: ConnectionState::Connecting,
            logged_in: false,
            silent_handover_eligible: false,
            closed: false,
        }
    }
}

impl Default for ChangeDisplayRecord {
    fn default() -> Self {
        Self {
            time: Instant::now()
                - TokioDuration::from_secs(CHANGE_RESOLUTION_VALID_TIMEOUT_SECS + 1),
            display: 0,
            width: 0,
            height: 0,
        }
    }
}

impl ChangeDisplayRecord {
    fn new(display: i32, width: i32, height: i32) -> Self {
        Self {
            time: Instant::now(),
            display,
            width,
            height,
        }
    }

    pub fn is_the_same_record(&self, display: i32, width: i32, height: i32) -> bool {
        self.time.elapsed().as_secs() < CHANGE_RESOLUTION_VALID_TIMEOUT_SECS
            && self.display == display
            && self.width == width
            && self.height == height
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
impl SessionPermissionConfig {
    pub fn is_text_clipboard_required(&self) -> bool {
        *self.server_clipboard_enabled.read().unwrap()
            && *self.server_keyboard_enabled.read().unwrap()
            && !self.lc.read().unwrap().disable_clipboard.v
            && !self.lc.read().unwrap().view_only.v
    }

    #[cfg(feature = "unix-file-copy-paste")]
    pub fn is_file_clipboard_required(&self) -> bool {
        let lc = self.lc.read().unwrap();
        *self.server_keyboard_enabled.read().unwrap()
            && *self.server_file_transfer_enabled.read().unwrap()
            && lc.enable_file_copy_paste.v
            && !lc.view_only.v
    }
}

impl<T: InvokeUiSession> Session<T> {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn get_permission_config(&self) -> SessionPermissionConfig {
        SessionPermissionConfig {
            lc: self.lc.clone(),
            server_keyboard_enabled: self.server_keyboard_enabled.clone(),
            server_file_transfer_enabled: self.server_file_transfer_enabled.clone(),
            server_clipboard_enabled: self.server_clipboard_enabled.clone(),
        }
    }

    pub fn is_file_transfer(&self) -> bool {
        self.lc
            .read()
            .unwrap()
            .conn_type
            .eq(&ConnType::FILE_TRANSFER)
    }

    pub fn is_default(&self) -> bool {
        self.lc
            .read()
            .unwrap()
            .conn_type
            .eq(&ConnType::DEFAULT_CONN)
    }

    pub fn is_view_camera(&self) -> bool {
        self.lc.read().unwrap().conn_type.eq(&ConnType::VIEW_CAMERA)
    }

    pub fn is_terminal(&self) -> bool {
        self.lc.read().unwrap().conn_type.eq(&ConnType::TERMINAL)
    }

    pub fn is_port_forward(&self) -> bool {
        let conn_type = self.lc.read().unwrap().conn_type;
        conn_type == ConnType::PORT_FORWARD || conn_type == ConnType::RDP
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn is_rdp(&self) -> bool {
        self.lc.read().unwrap().conn_type.eq(&ConnType::RDP)
    }

    #[cfg(feature = "flutter")]
    pub fn is_multi_ui_session(&self) -> bool {
        self.ui_handler.is_multi_ui_session()
    }

    pub fn get_view_style(&self) -> String {
        self.lc.read().unwrap().view_style.clone()
    }

    pub fn get_scroll_style(&self) -> String {
        self.lc.read().unwrap().scroll_style.clone()
    }

    pub fn get_edge_scroll_edge_thickness(&self) -> i32 {
        self.lc.read().unwrap().edge_scroll_edge_thickness
    }

    pub fn get_image_quality(&self) -> String {
        self.lc.read().unwrap().image_quality.clone()
    }

    pub fn get_custom_image_quality(&self) -> Vec<i32> {
        self.lc.read().unwrap().custom_image_quality.clone()
    }

    pub fn get_peer_version(&self) -> i64 {
        self.lc.read().unwrap().version.clone()
    }

    pub fn get_trackpad_speed(&self) -> i32 {
        self.lc.read().unwrap().trackpad_speed
    }

    pub fn fallback_keyboard_mode(&self) -> String {
        let peer_version = self.get_peer_version();
        let platform = self.peer_platform();

        let supported_modes = get_supported_keyboard_modes(peer_version, &platform);
        if let Some(mode) = supported_modes.first() {
            return mode.to_string();
        } else {
            if self.get_peer_version() >= get_version_number("1.2.0") {
                return KeyboardMode::Map.to_string();
            } else {
                return KeyboardMode::Legacy.to_string();
            }
        }
    }

    // Caution: This function must be called after peer info is received.
    pub fn get_keyboard_mode(&self) -> String {
        let mode = self.lc.read().unwrap().keyboard_mode.clone();
        let keyboard_mode = KeyboardMode::from_str(&mode);

        // Note: peer_version is 0 before peer info is received.
        let peer_version = self.get_peer_version();
        let platform = self.peer_platform();

        // Saved keyboard mode still exists in this version.
        if let Ok(mode) = keyboard_mode {
            if is_keyboard_mode_supported(&mode, peer_version, &platform) {
                return mode.to_string();
            }
        }
        self.fallback_keyboard_mode()
    }

    pub fn is_keyboard_mode_supported(&self, mode: String) -> bool {
        if let Ok(mode) = KeyboardMode::from_str(&mode[..]) {
            crate::common::is_keyboard_mode_supported(
                &mode,
                self.get_peer_version(),
                &self.peer_platform(),
            )
        } else {
            false
        }
    }

    pub fn save_keyboard_mode(&self, value: String) {
        self.lc.write().unwrap().save_keyboard_mode(value);
    }

    pub fn get_reverse_mouse_wheel(&self) -> String {
        self.lc.read().unwrap().reverse_mouse_wheel.clone()
    }

    pub fn get_displays_as_individual_windows(&self) -> String {
        self.lc
            .read()
            .unwrap()
            .displays_as_individual_windows
            .clone()
    }

    pub fn get_use_all_my_displays_for_the_remote_session(&self) -> String {
        self.lc
            .read()
            .unwrap()
            .use_all_my_displays_for_the_remote_session
            .clone()
    }

    pub fn save_reverse_mouse_wheel(&self, value: String) {
        self.lc.write().unwrap().save_reverse_mouse_wheel(value);
    }

    pub fn save_displays_as_individual_windows(&self, value: String) {
        self.lc
            .write()
            .unwrap()
            .save_displays_as_individual_windows(value);
    }

    pub fn save_use_all_my_displays_for_the_remote_session(&self, value: String) {
        self.lc
            .write()
            .unwrap()
            .save_use_all_my_displays_for_the_remote_session(value);
    }

    pub fn save_view_style(&self, value: String) {
        self.lc.write().unwrap().save_view_style(value);
    }

    pub fn save_scroll_style(&self, value: String) {
        self.lc.write().unwrap().save_scroll_style(value);
    }

    pub fn save_edge_scroll_edge_thickness(&self, value: i32) {
        self.lc
            .write()
            .unwrap()
            .save_edge_scroll_edge_thickness(value);
    }

    pub fn save_flutter_option(&self, k: String, v: String) {
        self.lc.write().unwrap().save_ui_flutter(k, v);
    }

    pub fn get_flutter_option(&self, k: String) -> String {
        self.lc.read().unwrap().get_ui_flutter(&k)
    }

    pub fn toggle_option(&self, name: String) {
        let msg = self.lc.write().unwrap().toggle_option(name.clone());
        #[cfg(all(target_os = "windows", not(feature = "flutter")))]
        if name == keys::OPTION_ENABLE_FILE_COPY_PASTE {
            self.send(Data::ToggleClipboardFile);
        }
        if let Some(msg) = msg {
            self.send(Data::Message(msg));
        }
    }

    pub fn toggle_privacy_mode(&self, impl_key: String, on: bool) {
        let mut misc = Misc::new();
        misc.set_toggle_privacy_mode(TogglePrivacyMode {
            impl_key,
            on,
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_misc(misc);
        self.send(Data::Message(msg_out));
    }

    pub fn get_toggle_option(&self, name: String) -> bool {
        self.lc.read().unwrap().get_toggle_option(&name)
    }

    #[cfg(not(feature = "flutter"))]
    pub fn is_privacy_mode_supported(&self) -> bool {
        self.lc.read().unwrap().is_privacy_mode_supported()
    }

    pub fn is_text_clipboard_required(&self) -> bool {
        *self.server_clipboard_enabled.read().unwrap()
            && *self.server_keyboard_enabled.read().unwrap()
            && !self.lc.read().unwrap().disable_clipboard.v
            && !self.lc.read().unwrap().view_only.v
    }

    pub fn is_text_clipboard_ready(&self) -> bool {
        self.is_default()
            && self.connection_round_state.lock().unwrap().is_logged_in()
            && self.is_text_clipboard_required()
    }

    pub fn send_text_clipboard(&self, text: String) -> bool {
        if !self.is_text_clipboard_ready() {
            return false;
        }
        let (peer_version, peer_platform) = {
            let lc = self.lc.read().unwrap();
            lc.peer_info
                .as_ref()
                .map(|pi| (pi.version.clone(), pi.platform.clone()))
                .unwrap_or_default()
        };
        let Some(msg) = build_text_clipboard_message(text, &peer_version, &peer_platform) else {
            return false;
        };
        let sent = self
            .sender
            .read()
            .unwrap()
            .as_ref()
            .is_some_and(|tx| tx.send(Data::Message(msg)).is_ok());
        if sent {
            self.text_clipboard_sent_seq.fetch_add(1, Ordering::SeqCst);
        }
        sent
    }

    #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
    pub fn is_file_clipboard_required(&self) -> bool {
        let lc = self.lc.read().unwrap();
        *self.server_keyboard_enabled.read().unwrap()
            && *self.server_file_transfer_enabled.read().unwrap()
            && lc.enable_file_copy_paste.v
            && !lc.view_only.v
    }

    #[cfg(feature = "flutter")]
    pub fn refresh_video(&self, display: i32) {
        if crate::common::is_support_multi_ui_session_num(self.lc.read().unwrap().version) {
            self.send(Data::Message(LoginConfigHandler::refresh_display(
                display as _,
            )));
        } else {
            self.send(Data::Message(LoginConfigHandler::refresh()));
        }
    }

    pub fn toggle_virtual_display(&self, index: i32, on: bool) {
        let mut misc = Misc::new();
        misc.set_toggle_virtual_display(ToggleVirtualDisplay {
            display: index,
            on,
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_misc(misc);
        self.send(Data::Message(msg_out));
    }

    #[cfg(not(feature = "flutter"))]
    pub fn refresh_video(&self, _display: i32) {
        self.send(Data::Message(LoginConfigHandler::refresh()));
    }

    pub fn record_screen(&self, start: bool) {
        self.send(Data::RecordScreen(start));
    }

    pub fn is_screenshot_supported(&self) -> bool {
        crate::common::is_support_screenshot_num(self.lc.read().unwrap().version)
    }

    pub fn take_screenshot(&self, display: i32, sid: String) {
        self.send(Data::TakeScreenshot((display, sid)));
    }

    pub fn is_recording(&self) -> bool {
        self.lc.read().unwrap().record_state
    }

    pub fn save_custom_image_quality(&self, custom_image_quality: i32) {
        let msg = self
            .lc
            .write()
            .unwrap()
            .save_custom_image_quality(custom_image_quality);
        self.send(Data::Message(msg));
    }

    pub fn save_image_quality(&self, value: String) {
        let msg = self.lc.write().unwrap().save_image_quality(value.clone());
        if let Some(msg) = msg {
            self.send(Data::Message(msg));
        }
        if value != "custom" {
            let custom_fps = *self.lc.read().unwrap().custom_fps.lock().unwrap();
            if custom_fps.unwrap_or(30) != 30 {
                // non custom quality use 30 fps
                let msg = self.lc.write().unwrap().set_custom_fps(30, false);
                self.send(Data::Message(msg));
            }
        }
    }

    pub fn save_trackpad_speed(&self, trackpad_speed: i32) {
        self.lc.write().unwrap().save_trackpad_speed(trackpad_speed);
    }

    pub fn set_custom_fps(&self, custom_fps: i32) {
        let msg = self.lc.write().unwrap().set_custom_fps(custom_fps, true);
        self.send(Data::Message(msg));
    }

    pub fn get_remember(&self) -> bool {
        self.lc.read().unwrap().remember
    }

    #[cfg(not(feature = "flutter"))]
    pub fn set_write_override(
        &mut self,
        job_id: i32,
        file_num: i32,
        is_override: bool,
        remember: bool,
        is_upload: bool,
    ) -> bool {
        self.send(Data::SetConfirmOverrideFile((
            job_id,
            file_num,
            is_override,
            remember,
            is_upload,
        )));
        true
    }

    pub fn alternative_codecs(&self) -> (bool, bool, bool, bool) {
        let luid = self.lc.read().unwrap().adapter_luid;
        let mark_unsupported = self.lc.read().unwrap().mark_unsupported.clone();
        let decoder = scrap::codec::Decoder::supported_decodings(
            None,
            use_texture_render(),
            luid,
            &mark_unsupported,
        );
        let mut vp8 = decoder.ability_vp8 > 0;
        let mut av1 = decoder.ability_av1 > 0;
        let mut h264 = decoder.ability_h264 > 0;
        let mut h265 = decoder.ability_h265 > 0;
        let enc = &self.lc.read().unwrap().supported_encoding;
        vp8 = vp8 && enc.vp8;
        av1 = av1 && enc.av1;
        h264 = h264 && enc.h264;
        h265 = h265 && enc.h265;
        (vp8, av1, h264, h265)
    }

    pub fn update_supported_decodings(&self) {
        let msg = self.lc.write().unwrap().update_supported_decodings();
        self.send(Data::Message(msg));
    }

    pub fn use_texture_render_changed(&self) {
        self.send(Data::ResetDecoder(None));
        self.update_supported_decodings();
        self.send(Data::Message(LoginConfigHandler::refresh()));
    }

    pub fn restart_remote_device(&self) {
        let mut lc = self.lc.write().unwrap();
        lc.mark_restarting_remote_device();
        let msg = lc.restart_remote_device();
        self.send(Data::Message(msg));
    }

    pub fn get_audit_server(&self, typ: String) -> String {
        if LocalConfig::get_option("access_token").is_empty() {
            return "".to_owned();
        }
        crate::get_audit_server(
            Config::get_option("api-server"),
            Config::get_option("custom-rendezvous-server"),
            typ,
        )
    }

    pub fn send_note(&self, note: String) {
        let url = self.get_audit_server("conn".to_string());
        let id = self.get_id();
        let session_id = self.lc.read().unwrap().session_id;
        *self.last_audit_note.lock().unwrap() = note.clone();
        std::thread::spawn(move || {
            send_note(url, id, session_id, note);
        });
    }

    #[cfg(not(feature = "flutter"))]
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn is_xfce(&self) -> bool {
        crate::platform::is_xfce()
    }

    pub fn remove_port_forward(&self, port: i32) {
        let mut config = self.load_config();
        config.port_forwards = config
            .port_forwards
            .drain(..)
            .filter(|x| x.0 != port)
            .collect();
        self.save_config(config);
        self.send(Data::RemovePortForward(port));
    }

    pub fn add_port_forward(&self, port: i32, remote_host: String, remote_port: i32) {
        let mut config = self.load_config();
        if config
            .port_forwards
            .iter()
            .filter(|x| x.0 == port)
            .next()
            .is_some()
        {
            return;
        }
        let pf = (port, remote_host, remote_port);
        config.port_forwards.push(pf.clone());
        self.save_config(config);
        self.send(Data::AddPortForward(pf));
    }

    pub fn get_option(&self, k: String) -> String {
        if k.eq("remote_dir") {
            return self.lc.read().unwrap().get_remote_dir();
        }
        self.lc.read().unwrap().get_option(&k)
    }

    pub fn set_option(&self, k: String, mut v: String) {
        let mut lc = self.lc.write().unwrap();
        if k.eq("remote_dir") {
            v = lc.get_all_remote_dir(v);
        }
        lc.set_option(k, v);
    }

    #[inline]
    pub fn load_config(&self) -> PeerConfig {
        self.lc.read().unwrap().load_config()
    }

    #[inline]
    pub(super) fn save_config(&self, config: PeerConfig) {
        self.lc.write().unwrap().save_config(config);
    }

    pub fn is_restarting_remote_device(&self) -> bool {
        self.lc.read().unwrap().is_restarting_remote_device()
    }

    #[inline]
    pub fn peer_platform(&self) -> String {
        self.lc.read().unwrap().info.platform.clone()
    }

    pub fn get_platform(&self, is_remote: bool) -> String {
        if is_remote {
            self.peer_platform()
        } else {
            whoami::platform().to_string()
        }
    }

    pub fn get_path_sep(&self, is_remote: bool) -> &'static str {
        let p = self.get_platform(is_remote);
        if &p == crate::PLATFORM_WINDOWS {
            return "\\";
        } else {
            return "/";
        }
    }

    pub fn input_os_password(&self, pass: String, activate: bool) {
        input_os_password(pass, activate, self.clone());
    }

    #[cfg(not(feature = "flutter"))]
    pub fn get_chatbox(&self) -> String {
        #[cfg(feature = "inline")]
        return crate::ui::inline::get_chatbox();
        #[cfg(not(feature = "inline"))]
        return "".to_owned();
    }

    pub fn swap_modifier_key(&self, msg: &mut KeyEvent) {
        let allow_swap_key = self.get_toggle_option("allow_swap_key".to_string());
        if allow_swap_key {
            apply_swap_modifier_key(msg, &self.peer_platform());
        }
    }

    pub fn send_key_event(&self, evt: &KeyEvent) {
        // mode: legacy(0), map(1), translate(2), auto(3)

        let mut msg = evt.clone();
        self.swap_modifier_key(&mut msg);
        let mut msg_out = Message::new();
        msg_out.set_key_event(msg);
        self.send(Data::Message(msg_out));
    }

    pub fn send_chat(&self, text: String) {
        let mut misc = Misc::new();
        misc.set_chat_message(ChatMessage {
            text,
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_misc(misc);
        self.send(Data::Message(msg_out));
    }

    // Terminal methods
    pub fn open_terminal(&self, terminal_id: i32, rows: u32, cols: u32) {
        let mut action = TerminalAction::new();
        action.set_open(OpenTerminal {
            terminal_id,
            rows,
            cols,
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_terminal_action(action);
        self.send(Data::Message(msg_out));
    }

    pub fn send_terminal_input(&self, terminal_id: i32, data: String) {
        let mut action = TerminalAction::new();
        action.set_data(TerminalData {
            terminal_id,
            data: bytes::Bytes::from(data.into_bytes()),
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_terminal_action(action);
        self.send(Data::Message(msg_out));
    }

    pub fn resize_terminal(&self, terminal_id: i32, rows: u32, cols: u32) {
        let mut action = TerminalAction::new();
        action.set_resize(ResizeTerminal {
            terminal_id,
            rows,
            cols,
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_terminal_action(action);
        self.send(Data::Message(msg_out));
    }

    pub fn close_terminal(&self, terminal_id: i32) {
        let mut action = TerminalAction::new();
        action.set_close(CloseTerminal {
            terminal_id,
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_terminal_action(action);
        self.send(Data::Message(msg_out));
    }

    pub fn capture_displays(&self, add: Vec<i32>, sub: Vec<i32>, set: Vec<i32>) {
        let mut misc = Misc::new();
        misc.set_capture_displays(CaptureDisplays {
            add,
            sub,
            set,
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_misc(misc);
        self.send(Data::Message(msg_out));
    }

    pub fn switch_display(&self, display: i32) {
        // Scrub any legacy persisted custom resolution and never silently mutate
        // the host's resolution when switching monitors.
        self.lc
            .write()
            .unwrap()
            .set_custom_resolution(display, None);

        let mut misc = Misc::new();
        misc.set_switch_display(SwitchDisplay {
            display,
            width: 0,
            height: 0,
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_misc(misc);
        self.send(Data::Message(msg_out));

        if !use_texture_render() {
            self.capture_displays(vec![], vec![], vec![display]);
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn enter(&self, keyboard_mode: String) {
        let session_id = self.lc.read().unwrap().session_id as u128;
        keyboard::client::change_grab_status(GrabState::Run, &keyboard_mode, session_id);
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn leave(&self, keyboard_mode: String) {
        let session_id = self.lc.read().unwrap().session_id as u128;
        keyboard::client::change_grab_status(GrabState::Wait, &keyboard_mode, session_id);
    }

    // flutter only TODO new input
    pub fn input_key(
        &self,
        name: &str,
        down: bool,
        press: bool,
        alt: bool,
        ctrl: bool,
        shift: bool,
        command: bool,
    ) {
        let chars: Vec<char> = name.chars().collect();
        if chars.len() == 1 {
            let key = Key::_Raw(chars[0] as _);
            self._input_key(key, down, press, alt, ctrl, shift, command);
        } else {
            if let Some(key) = KEY_MAP.get(name) {
                self._input_key(key.clone(), down, press, alt, ctrl, shift, command);
            }
        }
    }

    pub fn input_string(&self, value: &str) {
        let mut key_event = KeyEvent::new();
        key_event.set_seq(value.to_owned());
        let mut msg_out = Message::new();
        msg_out.set_key_event(key_event);
        self.send(Data::Message(msg_out));
    }

    #[cfg(any(target_os = "ios"))]
    pub fn handle_flutter_raw_key_event(
        &self,
        _session_id: SessionID,
        _keyboard_mode: &str,
        _name: &str,
        _platform_code: i32,
        _position_code: i32,
        _lock_modes: i32,
        _down_or_up: bool,
    ) {
    }

    #[cfg(not(any(target_os = "ios")))]
    pub fn handle_flutter_raw_key_event(
        &self,
        session_id: SessionID,
        keyboard_mode: &str,
        name: &str,
        platform_code: i32,
        position_code: i32,
        lock_modes: i32,
        down_or_up: bool,
    ) {
        if name == "flutter_key" {
            self._handle_key_flutter_simulation(keyboard_mode, platform_code, down_or_up);
        } else {
            self._handle_raw_key_non_flutter_simulation(
                session_id,
                keyboard_mode,
                platform_code,
                position_code,
                lock_modes,
                down_or_up,
            );
        }
    }

    #[cfg(not(any(target_os = "ios")))]
    fn _handle_raw_key_non_flutter_simulation(
        &self,
        session_id: SessionID,
        keyboard_mode: &str,
        platform_code: i32,
        position_code: i32,
        lock_modes: i32,
        down_or_up: bool,
    ) {
        if position_code < 0 || platform_code < 0 {
            return;
        }
        let platform_code: u32 = platform_code as _;
        let position_code: KeyCode = position_code as _;

        #[cfg(not(target_os = "windows"))]
        let key = rdev::key_from_code(position_code) as rdev::Key;
        // Windows requires special handling
        #[cfg(target_os = "windows")]
        let key = rdev::get_win_key(platform_code, position_code);

        let event_type = if down_or_up {
            KeyPress(key)
        } else {
            KeyRelease(key)
        };
        let event = Event {
            time: SystemTime::now(),
            unicode: None,
            platform_code,
            position_code: position_code as _,
            event_type,
            usb_hid: 0,
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            extra_data: 0,
        };
        keyboard::client::process_event_with_session(
            keyboard_mode,
            &event,
            Some(lock_modes),
            self,
            session_id,
        );
    }

    pub fn handle_flutter_key_event(
        &self,
        session_id: SessionID,
        keyboard_mode: &str,
        character: &str,
        usb_hid: i32,
        lock_modes: i32,
        down_or_up: bool,
    ) {
        if character == "flutter_key" {
            self._handle_key_flutter_simulation(keyboard_mode, usb_hid, down_or_up);
        } else {
            self._handle_key_non_flutter_simulation(
                session_id,
                keyboard_mode,
                character,
                usb_hid,
                lock_modes,
                down_or_up,
            );
        }
    }

    fn _handle_key_flutter_simulation(
        &self,
        _keyboard_mode: &str,
        platform_code: i32,
        down_or_up: bool,
    ) {
        // https://github.com/flutter/flutter/blob/master/packages/flutter/lib/src/services/keyboard_key.g.dart#L4356
        let ctrl_key = match platform_code {
            0x007f => Some(ControlKey::VolumeMute),
            0x0080 => Some(ControlKey::VolumeUp),
            0x0081 => Some(ControlKey::VolumeDown),
            0x0066 => Some(ControlKey::Power),
            _ => None,
        };
        let Some(ctrl_key) = ctrl_key else { return };
        let mut key_event = KeyEvent {
            mode: KeyboardMode::Translate.into(),
            down: down_or_up,
            ..Default::default()
        };
        key_event.set_control_key(ctrl_key);
        self.send_key_event(&key_event);
    }

    fn _handle_key_non_flutter_simulation(
        &self,
        session_id: SessionID,
        keyboard_mode: &str,
        character: &str,
        usb_hid: i32,
        lock_modes: i32,
        down_or_up: bool,
    ) {
        let key = rdev::usb_hid_key_from_code(usb_hid as _);

        #[cfg(any(target_os = "android", target_os = "ios"))]
        let position_code: KeyCode = 0;
        #[cfg(any(target_os = "android", target_os = "ios"))]
        let platform_code: KeyCode = 0;

        #[cfg(target_os = "windows")]
        let platform_code: u32 = rdev::win_code_from_key(key).unwrap_or(0);
        #[cfg(target_os = "windows")]
        let position_code: KeyCode = rdev::win_scancode_from_key(key).unwrap_or(0) as _;

        #[cfg(not(any(target_os = "windows", target_os = "android", target_os = "ios")))]
        let position_code: KeyCode = rdev::code_from_key(key).unwrap_or(0) as _;
        #[cfg(not(any(
            target_os = "windows",
            target_os = "android",
            target_os = "ios",
            target_os = "linux"
        )))]
        let platform_code: u32 = position_code as _;
        // For translate mode.
        // We need to set the platform code (keysym) if is AltGr.
        // https://github.com/rustdesk/rustdesk/blob/07cf1b4db5ef2f925efd3b16b87c33ce03c94809/src/keyboard.rs#L1029
        // https://github.com/flutter/flutter/issues/153811
        #[cfg(target_os = "linux")]
        let platform_code: u32 = position_code as _;

        let event_type = if down_or_up {
            KeyPress(key)
        } else {
            KeyRelease(key)
        };
        let event = Event {
            time: SystemTime::now(),
            unicode: if character.is_empty() {
                None
            } else {
                Some(rdev::UnicodeInfo {
                    name: Some(character.to_string()),
                    unicode: character.encode_utf16().collect(),
                    // is_dead: is not correct here, because flutter cannot detect deadcode for now.
                    is_dead: false,
                })
            },
            platform_code,
            position_code: position_code as _,
            event_type,
            #[cfg(any(target_os = "android", target_os = "ios"))]
            usb_hid: usb_hid as _,
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            usb_hid: 0,
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            extra_data: 0,
        };
        keyboard::client::process_event_with_session(
            keyboard_mode,
            &event,
            Some(lock_modes),
            self,
            session_id,
        );
    }

    // flutter only TODO new input
    fn _input_key(
        &self,
        key: Key,
        down: bool,
        press: bool,
        alt: bool,
        ctrl: bool,
        shift: bool,
        command: bool,
    ) {
        let v = if press {
            3
        } else if down {
            1
        } else {
            0
        };
        let mut key_event = KeyEvent::new();
        match key {
            Key::Chr(chr) => {
                key_event.set_chr(chr);
            }
            Key::ControlKey(key) => {
                key_event.set_control_key(key.clone());
            }
            Key::_Raw(raw) => {
                key_event.set_chr(raw);
            }
        }

        if v == 1 {
            key_event.down = true;
        } else if v == 3 {
            key_event.press = true;
        }
        keyboard::client::legacy_modifiers(&mut key_event, alt, ctrl, shift, command);
        key_event.mode = KeyboardMode::Legacy.into();

        self.send_key_event(&key_event);
    }

    pub fn send_touch_scale(&self, scale: i32, alt: bool, ctrl: bool, shift: bool, command: bool) {
        let scale_evt = TouchScaleUpdate {
            scale,
            ..Default::default()
        };
        let mut touch_evt = TouchEvent::new();
        touch_evt.set_scale_update(scale_evt);
        let mut evt = PointerDeviceEvent::new();
        evt.set_touch_event(touch_evt);
        send_pointer_device_event(evt, alt, ctrl, shift, command, self);
    }

    pub fn send_touch_pan_event(
        &self,
        event: &str,
        x: i32,
        y: i32,
        alt: bool,
        ctrl: bool,
        shift: bool,
        command: bool,
    ) {
        let mut touch_evt = TouchEvent::new();
        match event {
            "pan_start" => {
                touch_evt.set_pan_start(TouchPanStart {
                    x,
                    y,
                    ..Default::default()
                });
            }
            "pan_update" => {
                let (x, y) = self.get_scroll_xy((x, y));
                touch_evt.set_pan_update(TouchPanUpdate {
                    x,
                    y,
                    ..Default::default()
                });
            }
            "pan_end" => {
                touch_evt.set_pan_end(TouchPanEnd {
                    x,
                    y,
                    ..Default::default()
                });
            }
            _ => {
                log::warn!("unknown touch pan event: {}", event);
                return;
            }
        };
        let mut evt = PointerDeviceEvent::new();
        evt.set_touch_event(touch_evt);
        send_pointer_device_event(evt, alt, ctrl, shift, command, self);
    }

    #[inline]
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn is_scroll_reverse_mode(&self) -> bool {
        self.lc.read().unwrap().reverse_mouse_wheel.eq("Y")
    }

    #[inline]
    fn get_scroll_xy(&self, xy: (i32, i32)) -> (i32, i32) {
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if self.is_scroll_reverse_mode() {
            return (-xy.0, -xy.1);
        }
        xy
    }

    pub fn send_mouse(
        &self,
        mut mask: i32,
        x: i32,
        y: i32,
        alt: bool,
        ctrl: bool,
        shift: bool,
        command: bool,
    ) {
        #[allow(unused_mut)]
        let mut command = command;
        #[cfg(windows)]
        {
            if !command && crate::platform::windows::get_win_key_state() {
                command = true;
            }
        }

        // Compute event type once using MOUSE_TYPE_MASK for reuse
        let event_type = mask & MOUSE_TYPE_MASK;
        let (x, y) = if event_type == MOUSE_TYPE_WHEEL || event_type == MOUSE_TYPE_TRACKPAD {
            self.get_scroll_xy((x, y))
        } else {
            (x, y)
        };
        #[cfg(any(target_os = "android", target_os = "ios"))]
        let (x, y) = if event_type == MOUSE_TYPE_WHEEL || event_type == MOUSE_TYPE_TRACKPAD {
            mobile_wheel::mobile_wheel_delta((x, y), &self.lc.read().unwrap().reverse_mouse_wheel)
        } else {
            (x, y)
        };

        // #[cfg(not(any(target_os = "android", target_os = "ios")))]
        let (alt, ctrl, shift, command) =
            keyboard::client::get_modifiers_state(alt, ctrl, shift, command);
        let is_left = (mask & (MOUSE_BUTTON_LEFT << 3)) > 0;
        let is_right = (mask & (MOUSE_BUTTON_RIGHT << 3)) > 0;
        if is_left ^ is_right {
            let swap_lr = self.get_toggle_option("swap-left-right-mouse".to_string());
            if swap_lr {
                if is_left {
                    mask = (mask & (!(MOUSE_BUTTON_LEFT << 3))) | (MOUSE_BUTTON_RIGHT << 3);
                } else {
                    mask = (mask & (!(MOUSE_BUTTON_RIGHT << 3))) | (MOUSE_BUTTON_LEFT << 3);
                }
            }
        }

        send_mouse(mask, x, y, alt, ctrl, shift, command, self);
        // on macos, ctrl + left button down = right button down, up won't emit, so we need to
        // emit up myself if peer is not macos
        // to-do: how about ctrl + left from win to macos
        if cfg!(target_os = "macos") {
            let buttons = mask >> 3;
            if buttons == MOUSE_BUTTON_LEFT
                && event_type == MOUSE_TYPE_DOWN
                && ctrl
                && self.peer_platform() != "Mac OS"
            {
                self.send_mouse(
                    (MOUSE_BUTTON_LEFT << 3 | MOUSE_TYPE_UP) as _,
                    x,
                    y,
                    alt,
                    ctrl,
                    shift,
                    command,
                );
            }
        }
    }

    pub fn start_initial_round(&self) -> Option<u32> {
        self.start_initial_round_with(|cloned, round| {
            std::thread::spawn(move || {
                io_loop(cloned, round);
            })
        })
    }

    pub(crate) fn start_initial_round_with<F>(&self, spawn_round: F) -> Option<u32>
    where
        F: FnOnce(Session<T>, u32) -> std::thread::JoinHandle<()>,
    {
        let mut state = self.connection_round_state.lock().unwrap();
        if state.is_closed() {
            return None;
        }
        let mut thread_lock = self.thread.lock().unwrap();
        if thread_lock.is_some() {
            return None;
        }
        let round = state.new_round();
        let cloned = self.clone();
        *thread_lock = Some(spawn_round(cloned, round));
        Some(round)
    }

    pub(crate) fn install_sender_for_round(
        &self,
        round: u32,
        sender: mpsc::UnboundedSender<Data>,
    ) -> bool {
        let state = self.connection_round_state.lock().unwrap();
        if state.is_closed() || state.is_round_gt(round) {
            return false;
        }
        *self.sender.write().unwrap() = Some(sender);
        true
    }

    pub fn reconnect(&self, force_relay: bool) -> bool {
        self.reconnect_with(force_relay, |cloned, round| {
            std::thread::spawn(move || {
                io_loop(cloned, round);
            })
        })
    }

    pub(crate) fn reconnect_with<F>(&self, force_relay: bool, spawn_round: F) -> bool
    where
        F: FnOnce(Session<T>, u32) -> std::thread::JoinHandle<()>,
    {
        // 1. If current session is closed or connecting, do not reconnect.
        // 2. If the connection is established, send `Data::Close`.
        // 3. If the connection is disconnected, do nothing.
        let mut connection_round_state_lock = self.connection_round_state.lock().unwrap();
        if connection_round_state_lock.is_closed() {
            return false;
        }
        let mut should_close_prev = false;
        if self.thread.lock().unwrap().is_some() {
            match connection_round_state_lock.state {
                ConnectionState::Connecting => return false,
                ConnectionState::Connected => should_close_prev = true,
                ConnectionState::Disconnected => {}
            }
        }
        // Advance the round BEFORE sending `Data::Close` so the retiring round's
        // `io_loop` immediately observes `is_round_gt(prev_round) == true` and
        // suppresses any late socket reset / `KapiTakeoverClose` callbacks.
        let round = connection_round_state_lock.new_round();
        if should_close_prev {
            self.send(Data::Close);
        }
        drop(connection_round_state_lock);
        #[cfg(all(feature = "flutter", not(target_os = "ios")))]
        if self.is_default() {
            crate::flutter::update_text_clipboard_required();
        }
        // Reset per-round renderer/decoder state strictly after advancing the round
        // (so any retiring video thread stops decoding) and strictly before spawning
        // the replacement round (so its PeerInfo cannot race ahead).
        self.ui_handler.on_reconnect_started();

        let cloned = self.clone();

        // Update relay policy for this reconnect round; transient mobile first-frame
        // recovery forces relay for that single round without persisting `peer_relay`,
        // and a subsequent `force_relay == false` reconnect restores the persisted policy.
        self.lc
            .write()
            .unwrap()
            .apply_reconnect_relay_policy(force_relay);
        self.lc.write().unwrap().peer_info = None;
        self.reconnect_count.fetch_add(1, Ordering::SeqCst);
        let mut lock = self.thread.lock().unwrap();
        // No need to join the previous thread, because it will exit automatically.
        // And the previous thread will not change important states.
        *lock = Some(spawn_round(cloned, round));
        true
    }

    #[cfg(any(target_os = "android", target_os = "ios"))]
    pub fn try_failover_wss_relay_from_round(&self, expected_round: u32) -> bool {
        let mut connection_round_state_lock = self.connection_round_state.lock().unwrap();
        if connection_round_state_lock.is_closed()
            || connection_round_state_lock.is_round_gt(expected_round)
        {
            return false;
        }
        let mut should_close_prev = false;
        if self.thread.lock().unwrap().is_some() {
            match connection_round_state_lock.state {
                ConnectionState::Connecting => return false,
                ConnectionState::Connected => should_close_prev = true,
                ConnectionState::Disconnected => {}
            }
        }
        {
            let mut lc = self.lc.write().unwrap();
            if lc.wss_relay_failover_tried {
                return false;
            }
            lc.wss_relay_failover_tried = true;
            lc.transient_wss_relay_failover = true;
        }
        let round = connection_round_state_lock.new_round();
        if should_close_prev {
            self.send(Data::Close);
        }
        drop(connection_round_state_lock);
        #[cfg(all(feature = "flutter", not(target_os = "ios")))]
        if self.is_default() {
            crate::flutter::update_text_clipboard_required();
        }
        self.ui_handler.on_reconnect_started();

        let cloned = self.clone();
        self.lc
            .write()
            .unwrap()
            .apply_reconnect_relay_policy(false);
        self.lc.write().unwrap().peer_info = None;
        self.reconnect_count.fetch_add(1, Ordering::SeqCst);
        let mut lock = self.thread.lock().unwrap();
        *lock = Some(std::thread::spawn(move || {
            io_loop(cloned, round);
        }));
        true
    }

    #[cfg(not(feature = "flutter"))]
    pub fn get_icon_path(&self, file_type: i32, ext: String) -> String {
        let mut path = Config::icon_path();
        if file_type == FileType::DirLink as i32 {
            let new_path = path.join("dir_link");
            if !std::fs::metadata(&new_path).is_ok() {
                #[cfg(windows)]
                allow_err!(std::os::windows::fs::symlink_file(&path, &new_path));
                #[cfg(not(windows))]
                allow_err!(std::os::unix::fs::symlink(&path, &new_path));
            }
            path = new_path;
        } else if file_type == FileType::File as i32 {
            if !ext.is_empty() {
                path = path.join(format!("file.{}", ext));
            } else {
                path = path.join("file");
            }
            if !std::fs::metadata(&path).is_ok() {
                allow_err!(std::fs::File::create(&path));
            }
        } else if file_type == FileType::FileLink as i32 {
            let new_path = path.join("file_link");
            if !std::fs::metadata(&new_path).is_ok() {
                path = path.join("file");
                if !std::fs::metadata(&path).is_ok() {
                    allow_err!(std::fs::File::create(&path));
                }
                #[cfg(windows)]
                allow_err!(std::os::windows::fs::symlink_file(&path, &new_path));
                #[cfg(not(windows))]
                allow_err!(std::os::unix::fs::symlink(&path, &new_path));
            }
            path = new_path;
        } else if file_type == FileType::DirDrive as i32 {
            if cfg!(windows) {
                path = fs::get_path("C:");
            } else if cfg!(target_os = "macos") {
                if let Ok(entries) = fs::get_path("/Volumes/").read_dir() {
                    for entry in entries {
                        if let Ok(entry) = entry {
                            path = entry.path();
                            break;
                        }
                    }
                }
            }
        }
        fs::get_string(&path)
    }

    pub fn login(
        &self,
        os_username: String,
        os_password: String,
        password: String,
        remember: bool,
    ) {
        self.send(Data::Login((os_username, os_password, password, remember)));
    }

    pub fn send2fa(&self, code: String, trust_this_device: bool) {
        let mut msg_out = Message::new();
        msg_out.set_auth_2fa(Auth2FA {
            code,
            trust_this_device,
            ..Default::default()
        });
        self.send(Data::Message(msg_out));
    }

    pub fn get_enable_trusted_devices(&self) -> bool {
        self.lc.read().unwrap().enable_trusted_devices
    }

    pub fn new_rdp(&self) {
        self.send(Data::NewRDP);
    }

    pub fn close(&self) {
        self.connection_round_state.lock().unwrap().mark_closed();
        self.send(Data::Close);
    }

    pub fn is_closed(&self) -> bool {
        self.connection_round_state.lock().unwrap().is_closed()
    }

    pub fn continue_insecure_connection(&self, continue_insecure: bool) {
        let data = if continue_insecure {
            Data::ContinueInsecureConnection
        } else {
            Data::RejectInsecureConnection
        };
        self.send(data);
    }

    fn try_auto_start_job_str(is_reconnected: bool, job_str: &str) -> Option<String> {
        if is_reconnected {
            let job_str = job_str.trim();
            if let Some(stripped) = job_str.strip_suffix('}') {
                format!(r#"{},"auto_start": true}}"#, stripped).into()
            } else {
                // unreachable in normal cases
                log::warn!(
                    "The last character is not '}}': {}, auto start is ignored on flutter",
                    job_str
                );
                Some(job_str.to_owned())
            }
        } else {
            None
        }
    }

    pub fn load_last_jobs(&self) {
        self.clear_all_jobs();
        let pc = self.load_config();
        if pc.transfer.write_jobs.is_empty() && pc.transfer.read_jobs.is_empty() {
            // no last jobs
            return;
        }
        let reconnect_count_thr = if cfg!(feature = "flutter") { 0 } else { 1 };
        let is_reconnected = self.reconnect_count.load(Ordering::SeqCst) > reconnect_count_thr;
        // TODO: can add a confirm dialog
        let mut cnt = 1;
        for job_str in pc.transfer.read_jobs.iter() {
            if !job_str.is_empty() {
                self.load_last_job(
                    cnt,
                    Self::try_auto_start_job_str(is_reconnected, job_str)
                        .as_deref()
                        .unwrap_or(job_str),
                    is_reconnected,
                );
                cnt += 1;
                log::info!("restore read_job: {:?}", job_str);
            }
        }
        for job_str in pc.transfer.write_jobs.iter() {
            if !job_str.is_empty() {
                self.load_last_job(
                    cnt,
                    Self::try_auto_start_job_str(is_reconnected, job_str)
                        .as_deref()
                        .unwrap_or(job_str),
                    is_reconnected,
                );
                cnt += 1;
                log::info!("restore write_job: {:?}", job_str);
            }
        }
        self.update_transfer_list();
    }

    pub fn elevate_direct(&self) {
        self.send(Data::ElevateDirect);
    }

    pub fn elevate_with_logon(&self, username: String, password: String) {
        self.send(Data::ElevateWithLogon(username, password));
    }

    #[cfg(any(target_os = "android", target_os = "ios", not(feature = "flutter")))]
    pub fn switch_sides(&self) {}

    #[cfg(feature = "flutter")]
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::main(flavor = "current_thread")]
    pub async fn switch_sides(&self) {
        match crate::ipc::connect(1000, "").await {
            Ok(mut conn) => {
                if conn
                    .send(&crate::ipc::Data::SwitchSidesRequest(self.get_id()))
                    .await
                    .is_ok()
                {
                    if let Ok(Some(data)) = conn.next_timeout(1000).await {
                        match data {
                            crate::ipc::Data::SwitchSidesRequest(str_uuid) => {
                                if let Ok(uuid) = Uuid::from_str(&str_uuid) {
                                    let mut misc = Misc::new();
                                    misc.set_switch_sides_request(SwitchSidesRequest {
                                        uuid: Bytes::from(uuid.as_bytes().to_vec()),
                                        ..Default::default()
                                    });
                                    let mut msg_out = Message::new();
                                    msg_out.set_misc(misc);
                                    self.send(Data::Message(msg_out));
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
            Err(err) => {
                log::info!("server not started (will try to start): {}", err);
            }
        }
    }

    fn set_custom_resolution(&self, display: &SwitchDisplay) {
        // Resolution changes are session-only in KapiDesk: clear any legacy saved
        // custom resolution instead of persisting it across reconnects.
        self.lc
            .write()
            .unwrap()
            .set_custom_resolution(display.display, None);
    }

    #[inline]
    pub fn handle_peer_switch_display(&self, display: &SwitchDisplay) {
        self.ui_handler.switch_display(display);
        self.set_custom_resolution(display);
    }

    #[inline]
    pub fn change_resolution(&self, display: i32, width: i32, height: i32) {
        *self.last_change_display.lock().unwrap() =
            ChangeDisplayRecord::new(display, width, height);
        self.do_change_resolution(display, width, height);
    }

    #[inline]
    fn try_change_init_resolution(&self, display: i32) {
        // Never auto-change the host desktop resolution on connect; scrub any
        // legacy custom_resolutions entry saved by earlier builds.
        self.lc
            .write()
            .unwrap()
            .set_custom_resolution(display, None);
    }

    fn do_change_resolution(&self, display: i32, width: i32, height: i32) {
        let mut misc = Misc::new();
        let resolution = Resolution {
            width,
            height,
            ..Default::default()
        };
        if crate::common::is_support_multi_ui_session_num(self.lc.read().unwrap().version) {
            misc.set_change_display_resolution(DisplayResolution {
                display,
                resolution: Some(resolution).into(),
                ..Default::default()
            });
        } else {
            misc.set_change_resolution(resolution);
        }
        let mut msg = Message::new();
        msg.set_misc(misc);
        self.send(Data::Message(msg));
    }

    #[inline]
    pub fn request_voice_call(&self) {
        #[cfg(target_os = "linux")]
        std::thread::spawn(crate::ipc::start_pa);
        self.send(Data::NewVoiceCall);
    }

    #[inline]
    pub fn close_voice_call(&self) {
        self.send(Data::CloseVoiceCall);
    }

    pub fn send_selected_session_id(&self, sid: String) {
        if let Ok(sid) = sid.parse::<u32>() {
            self.lc.write().unwrap().selected_windows_session_id = Some(sid);
            let mut misc = Misc::new();
            misc.set_selected_sid(sid);
            let mut msg = Message::new();
            msg.set_misc(misc);
            self.send(Data::Message(msg));
            let pi = self.lc.read().unwrap().peer_info.clone();
            if let Some(pi) = pi {
                if pi.windows_sessions.current_sid == sid {
                    if self.is_file_transfer() {
                        if pi.username.is_empty() {
                            self.on_error(
                                "No active console user logged on, please connect and logon first.",
                            );
                        } else {
                            #[cfg(not(feature = "flutter"))]
                            {
                                let remote_dir = self.get_option("remote_dir".to_string());
                                let show_hidden =
                                    !self.get_option("remote_show_hidden".to_string()).is_empty();
                                self.read_remote_dir(remote_dir, show_hidden);
                            }
                        }
                    } else if !self.is_terminal() {
                        self.msgbox(
                            "success",
                            "Successful",
                            "Connected, waiting for image...",
                            "",
                        );
                    }
                }
            }
        } else {
            log::error!("selected invalid sid: {}", sid);
        }
    }

    #[inline]
    pub fn request_init_msgs(&self, display: usize) {
        self.send_message_query(display);
    }

    fn send_message_query(&self, display: usize) {
        let mut misc = Misc::new();
        misc.set_message_query(MessageQuery {
            switch_display: display as _,
            ..Default::default()
        });
        let mut msg = Message::new();
        msg.set_misc(misc);
        self.send(Data::Message(msg));
    }

    pub fn query_kapi_remote_auto_unlock_state(&self) {
        let mut misc = Misc::new();
        misc.set_kapi_auto_unlock_state_query(true);
        let mut msg = Message::new();
        msg.set_misc(misc);
        self.send(Data::Message(msg));
    }

    pub fn send_kapi_remote_auto_unlock_enroll(&self, mut req: KapiRemoteAutoUnlockEnrollRequest) {
        let req_id = req.request_id.clone();
        let mut misc = Misc::new();
        misc.set_kapi_auto_unlock_enroll_request(std::mem::take(&mut req));
        let mut msg = Message::new();
        msg.set_misc(misc);
        let send_err = match self.sender.read().unwrap().as_ref() {
            Some(sender) => match sender.send(Data::Message(msg)) {
                Ok(()) => None,
                Err(mpsc::error::SendError(mut unsent)) => {
                    if let Data::Message(ref mut m) = unsent {
                        if let Some(message::Union::Misc(ref mut ms)) = m.union {
                            if let Some(misc::Union::KapiAutoUnlockEnrollRequest(ref mut r)) =
                                ms.union
                            {
                                crate::kapi_privacy_guard::zeroize_string_bytes(&mut r.password);
                            }
                        }
                    }
                    Some(crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_SESSION_NOT_CONNECTED)
                }
            },
            None => {
                if let Some(message::Union::Misc(ref mut ms)) = msg.union {
                    if let Some(misc::Union::KapiAutoUnlockEnrollRequest(ref mut r)) = ms.union {
                        crate::kapi_privacy_guard::zeroize_string_bytes(&mut r.password);
                    }
                }
                Some(crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_SESSION_NOT_CONNECTED)
            }
        };
        if let Some(err_code) = send_err {
            self.ui_handler.push_custom_event(
                "kapi_auto_unlock_enroll_response",
                &[
                    ("request_id", &req_id),
                    ("ok", "false"),
                    ("error_code", err_code),
                    ("saved_to_host", "false"),
                    ("unlocked", "false"),
                    ("screen_locked", "false"),
                    ("auto_unlock_configured", "false"),
                    ("has_live_state", "false"),
                ],
            );
        }
    }

    pub fn get_conn_token(&self) -> Option<String> {
        self.lc.read().unwrap().get_conn_token()
    }

    pub fn printer_response(&self, id: i32, path: String, printer_name: String) {
        self.printer_names.write().unwrap().insert(id, printer_name);
        let to = std::env::temp_dir().join(format!("rustdesk_printer_{id}"));
        self.send(Data::SendFiles((
            id,
            base::fs::JobType::Printer,
            path,
            to.to_string_lossy().to_string(),
            0,
            false,
            true,
        )));
    }
}

pub trait InvokeUiSession: Send + Sync + Clone + 'static + Sized + Default {
    fn set_cursor_data(&self, cd: CursorData);
    fn set_cursor_id(&self, id: String);
    fn set_cursor_position(&self, cp: CursorPosition);
    fn set_display(&self, x: i32, y: i32, w: i32, h: i32, cursor_embedded: bool, scale: f64);
    fn switch_display(&self, display: &SwitchDisplay);
    fn set_peer_info(&self, peer_info: &PeerInfo); // flutter
    fn set_displays(&self, displays: &Vec<DisplayInfo>);
    fn set_platform_additions(&self, data: &str);
    fn on_connected(&self, conn_type: ConnType);
    fn update_privacy_mode(&self);
    fn set_permission(&self, name: &str, value: bool);
    fn close_success(&self);
    fn update_quality_status(&self, qs: QualityStatus);
    fn set_connection_type(&self, is_secured: bool, direct: bool, stream_type: &str);
    fn set_fingerprint(&self, fingerprint: String);
    fn job_error(&self, id: i32, err: String, file_num: i32);
    fn job_done(&self, id: i32, file_num: i32);
    fn clear_all_jobs(&self);
    fn new_message(&self, msg: String);
    fn update_transfer_list(&self);
    fn load_last_job(&self, cnt: i32, job_json: &str, auto_start: bool);
    fn update_folder_files(
        &self,
        id: i32,
        entries: &Vec<FileEntry>,
        path: String,
        is_local: bool,
        only_count: bool,
    );
    fn confirm_delete_files(&self, id: i32, i: i32, name: String);
    fn override_file_confirm(
        &self,
        id: i32,
        file_num: i32,
        to: String,
        is_upload: bool,
        is_identical: bool,
    );
    fn update_block_input_state(&self, on: bool);
    fn job_progress(&self, id: i32, file_num: i32, speed: f64, finished_size: f64);
    fn adapt_size(&self);
    fn on_rgba(&self, display: usize, rgba: &mut scrap::ImageRgb);
    fn msgbox(&self, msgtype: &str, title: &str, text: &str, link: &str, retry: bool);
    #[cfg(any(target_os = "android", target_os = "ios"))]
    fn clipboard(&self, content: String);
    fn cancel_msgbox(&self, tag: &str);
    fn switch_back(&self, id: &str);
    fn portable_service_running(&self, running: bool);
    fn on_voice_call_started(&self);
    fn on_voice_call_closed(&self, reason: &str);
    fn on_voice_call_waiting(&self);
    fn on_voice_call_incoming(&self);
    fn get_rgba(&self, display: usize) -> *const u8;
    fn next_rgba(&self, display: usize);
    #[cfg(all(feature = "vram", feature = "flutter"))]
    fn on_texture(&self, display: usize, texture: *mut c_void);
    #[cfg(all(feature = "flutter", any(target_os = "ios", target_os = "android")))]
    fn get_mobile_gpu_surface_handle(&self, _display: usize) -> usize {
        0
    }
    #[cfg(all(feature = "flutter", any(target_os = "ios", target_os = "android")))]
    fn on_mobile_gpu_frame(&self, _display: usize) {}
    fn set_multiple_windows_session(&self, sessions: Vec<WindowsSession>);
    fn set_current_display(&self, disp_idx: i32);
    #[cfg(feature = "flutter")]
    fn is_multi_ui_session(&self) -> bool;
    fn update_record_status(&self, start: bool);
    fn update_empty_dirs(&self, _res: ReadEmptyDirsResponse) {}
    fn printer_request(&self, id: i32, path: String);
    fn handle_screenshot_resp(&self, sid: String, msg: String);
    fn handle_terminal_response(&self, response: TerminalResponse);
    fn push_custom_event(&self, _name: &str, _fields: &[(&str, &str)]) {}
    fn on_reconnect_started(&self) {}
}

impl<T: InvokeUiSession> Deref for Session<T> {
    type Target = T;

    fn deref(&self) -> &Self::Target {
        &self.ui_handler
    }
}

impl<T: InvokeUiSession> DerefMut for Session<T> {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.ui_handler
    }
}

impl<T: InvokeUiSession> FileManager for Session<T> {}

#[async_trait]
impl<T: InvokeUiSession> Interface for Session<T> {
    fn get_lch(&self) -> Arc<RwLock<LoginConfigHandler>> {
        return self.lc.clone();
    }

    fn send(&self, data: Data) {
        if let Some(sender) = self.sender.read().unwrap().as_ref() {
            sender.send(data).ok();
        }
    }

    fn msgbox(&self, msgtype: &str, title: &str, text: &str, link: &str) {
        let direct = self.lc.read().unwrap().direct;
        let received = self.lc.read().unwrap().received;
        let retry_for_relay = direct == Some(true) && !received;
        let retry = check_if_retry(msgtype, title, text, retry_for_relay);
        self.ui_handler.msgbox(msgtype, title, text, link, retry);
    }

    fn handle_login_error(&self, err: &str) -> bool {
        handle_login_error(self.lc.clone(), err, self)
    }

    fn set_multiple_windows_session(&self, sessions: Vec<WindowsSession>) {
        self.ui_handler.set_multiple_windows_session(sessions);
    }

    fn handle_peer_info(&self, mut pi: PeerInfo) {
        log::debug!("handle_peer_info :{:?}", pi);
        self.lc.write().unwrap().peer_info = Some(pi.clone());
        if pi.current_display as usize >= pi.displays.len() {
            pi.current_display = 0;
        }
        if get_version_number(&pi.version) < get_version_number("1.1.10") {
            self.set_permission("restart", false);
        }
        if self.is_file_transfer() {
            if pi.username.is_empty() && pi.windows_sessions.sessions.is_empty() {
                self.on_error("No active console user logged on, please connect and logon first.");
                return;
            }
        } else if !self.is_port_forward() && !self.is_terminal() {
            if pi.displays.is_empty() {
                self.lc.write().unwrap().handle_peer_info(&pi);
                self.update_privacy_mode();
                let msg = if self.is_view_camera() {
                    "No cameras"
                } else {
                    "No displays"
                };
                self.msgbox("error", "Error", msg, "");
                return;
            }
            if !self.is_view_camera() {
                self.try_change_init_resolution(pi.current_display);
                let p = self.lc.read().unwrap().should_auto_login();
                if !p.is_empty() {
                    crate::client::auto_login(p, &pi, self.clone());
                }
            }
            let current = &pi.displays[pi.current_display as usize];
            self.set_display(
                current.x,
                current.y,
                current.width,
                current.height,
                current.cursor_embedded,
                current.scale,
            );
        }
        self.update_privacy_mode();
        // Clear audit_guid when connection is established successfully
        *self.audit_guid.lock().unwrap() = String::new();
        *self.last_audit_note.lock().unwrap() = String::new();
        // Save recent peers, then push event to flutter. So flutter can refresh peer page.
        self.lc.write().unwrap().handle_peer_info(&pi);
        self.set_peer_info(&pi);
        if self.is_file_transfer() {
            self.close_success();
        } else if !self.is_port_forward() && !self.is_terminal() {
            self.msgbox(
                "success",
                "Successful",
                "Connected, waiting for image...",
                "",
            );
        }
        self.on_connected(self.lc.read().unwrap().conn_type);
        #[cfg(windows)]
        {
            let mut path = std::env::temp_dir();
            path.push(self.get_id());
            let path = path.with_extension(crate::get_app_name().to_lowercase());
            std::fs::File::create(&path).ok();
            if let Some(path) = path.to_str() {
                crate::platform::windows::add_recent_document(&path);
            }
        }
        if !pi.windows_sessions.sessions.is_empty() {
            let selected = self
                .lc
                .read()
                .unwrap()
                .selected_windows_session_id
                .to_owned();
            if selected == Some(pi.windows_sessions.current_sid) {
                self.send_selected_session_id(pi.windows_sessions.current_sid.to_string());
            } else {
                self.set_multiple_windows_session(pi.windows_sessions.sessions.clone());
            }
        }
    }

    async fn handle_hash(&self, pass: &str, hash: Hash, trust: &mut crate::trusted_devices::client::Session, peer: &mut Stream) -> bool {
        handle_hash(self.lc.clone(), pass, hash, self, trust, peer).await
    }

    async fn handle_login_from_ui(
        &self,
        os_username: String,
        os_password: String,
        password: String,
        remember: bool,
        trust: &mut crate::trusted_devices::client::Session,
        peer: &mut Stream,
    ) {
        if let Err(error) = handle_login_from_ui(
            self.lc.clone(),
            os_username,
            os_password,
            password,
            remember,
            trust,
            peer,
        )
        .await {
            self.on_error(&error.to_string());
        }
    }

    async fn handle_test_delay(&self, t: TestDelay, peer: &mut Stream) {
        if !t.from_client {
            self.update_quality_status(QualityStatus {
                delay: Some(t.last_delay as _),
                target_bitrate: Some(t.target_bitrate as _),
                ..Default::default()
            });
            handle_test_delay(t, peer).await;
        }
    }

    fn swap_modifier_mouse(&self, msg: &mut base::protos::message::MouseEvent) {
        let allow_swap_key = self.get_toggle_option("allow_swap_key".to_string());
        if allow_swap_key {
            msg.modifiers = msg
                .modifiers
                .iter()
                .map(|ck| {
                    let ck = ck.enum_value_or_default();
                    let ck = match ck {
                        ControlKey::Control | ControlKey::RControl => ControlKey::Meta,
                        ControlKey::Meta | ControlKey::RWin => ControlKey::Control,
                        _ => ck,
                    };
                    hbb_common::protobuf::EnumOrUnknown::new(ck)
                })
                .collect();
        };
    }
}

/// Applies Ctrl <-> Cmd swapping to a [KeyEvent] while:
/// 1. Preserving left/right modifier symmetry (`RControl <-> RWin`), and
/// 2. Skipping keycode-table remapping of `msg.chr()` in `KeyboardMode::Legacy`
///    (where `chr` carries a Unicode scalar, so ASCII `'7'`/`';'`/`'6'`/`'>'`
///    would otherwise collide with macOS keycodes 55/59/54/62).
pub(crate) fn apply_swap_modifier_key(msg: &mut KeyEvent, peer_platform: &str) {
    if let Some(key_event::Union::ControlKey(ck)) = msg.union {
        let ck = ck.enum_value_or_default();
        let ck = match ck {
            ControlKey::Control => ControlKey::Meta,
            ControlKey::Meta => ControlKey::Control,
            ControlKey::RControl => ControlKey::RWin,
            ControlKey::RWin => ControlKey::RControl,
            _ => ck,
        };
        msg.set_control_key(ck);
    }
    msg.modifiers = msg
        .modifiers
        .iter()
        .map(|ck| {
            let ck = ck.enum_value_or_default();
            // `fix_modifiers` in `server/input_service.rs` only inspects left
            // `ControlKey::Control` / `ControlKey::Meta` flags, so normalize
            // right-hand modifier flags into those slots when swapping.
            let ck = match ck {
                ControlKey::Control | ControlKey::RControl => ControlKey::Meta,
                ControlKey::Meta | ControlKey::RWin => ControlKey::Control,
                _ => ck,
            };
            hbb_common::protobuf::EnumOrUnknown::new(ck)
        })
        .collect();

    let is_legacy = msg.mode.enum_value_or_default() == KeyboardMode::Legacy;
    let code = msg.chr();
    if code != 0 && !is_legacy {
        let mut peer = peer_platform.to_lowercase();
        peer.retain(|c| !c.is_whitespace());

        let key = match peer.as_str() {
            "windows" => {
                let key = rdev::win_key_from_scancode(code);
                let key = match key {
                    rdev::Key::ControlLeft => rdev::Key::MetaLeft,
                    rdev::Key::MetaLeft => rdev::Key::ControlLeft,
                    rdev::Key::ControlRight => rdev::Key::MetaRight,
                    rdev::Key::MetaRight => rdev::Key::ControlRight,
                    _ => key,
                };
                rdev::win_scancode_from_key(key).unwrap_or_default()
            }
            "macos" => {
                let key = rdev::macos_key_from_code(code as _);
                let key = match key {
                    rdev::Key::ControlLeft => rdev::Key::MetaLeft,
                    rdev::Key::MetaLeft => rdev::Key::ControlLeft,
                    rdev::Key::ControlRight => rdev::Key::MetaRight,
                    rdev::Key::MetaRight => rdev::Key::ControlRight,
                    _ => key,
                };
                rdev::macos_keycode_from_key(key).unwrap_or_default() as _
            }
            _ => {
                let key = rdev::linux_key_from_code(code);
                let key = match key {
                    rdev::Key::ControlLeft => rdev::Key::MetaLeft,
                    rdev::Key::MetaLeft => rdev::Key::ControlLeft,
                    rdev::Key::ControlRight => rdev::Key::MetaRight,
                    rdev::Key::MetaRight => rdev::Key::ControlRight,
                    _ => key,
                };
                rdev::linux_keycode_from_key(key).unwrap_or_default()
            }
        };
        msg.set_chr(key);
    }
}

impl<T: InvokeUiSession> Session<T> {
    pub fn can_silent_handover_reconnect(&self) -> bool {
        self.connection_round_state
            .lock()
            .unwrap()
            .is_silent_handover_eligible()
    }

    pub fn lock_screen(&self) {
        self.send_key_event(&crate::keyboard::client::event_lock_screen());
    }
    pub fn ctrl_alt_del(&self) {
        self.send_key_event(&crate::keyboard::client::event_ctrl_alt_del(
            &self.peer_platform(),
        ));
    }
}

pub(crate) fn resolve_rendezvous_token_from(access_token: &str, assist_token: &str) -> String {
    let access = access_token.trim();
    if !access.is_empty() {
        return access.to_owned();
    }
    assist_token.trim().to_owned()
}

fn resolve_rendezvous_token() -> String {
    resolve_rendezvous_token_from(
        &LocalConfig::get_option("access_token"),
        &LocalConfig::get_option("kapi-assist-token"),
    )
}

#[tokio::main(flavor = "current_thread")]
pub async fn io_loop<T: InvokeUiSession>(handler: Session<T>, round: u32) {
    #[cfg(any(target_os = "android", target_os = "ios"))]
    let (sender, receiver) = mpsc::unbounded_channel::<Data>();
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    let (sender, mut receiver) = mpsc::unbounded_channel::<Data>();
    if !handler.install_sender_for_round(round, sender.clone()) {
        return;
    }
    let token = resolve_rendezvous_token();
    let key = crate::get_key(false).await;
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    if handler.is_port_forward() {
        handler.lc.write().unwrap().port_forward_mux = crate::port_forward::mux_enabled();
        if handler.is_rdp() {
            let port = handler
                .get_option("rdp_port".to_owned())
                .parse::<i32>()
                .unwrap_or(3389);
            std::env::set_var(
                "rdp_username",
                handler.get_option("rdp_username".to_owned()),
            );
            std::env::set_var(
                "rdp_password",
                handler.get_option("rdp_password".to_owned()),
            );
            log::info!("Remote rdp port: {}", port);
            start_one_port_forward(handler, 0, "".to_owned(), port, receiver, &key, &token).await;
        } else if handler.args.len() == 0 {
            let pfs = handler.lc.read().unwrap().port_forwards.clone();
            let mut queues = HashMap::<i32, mpsc::UnboundedSender<Data>>::new();
            for d in pfs {
                sender.send(Data::AddPortForward(d)).ok();
            }
            loop {
                match receiver.recv().await {
                    Some(Data::AddPortForward((port, remote_host, remote_port))) => {
                        if port <= 0 || remote_port <= 0 {
                            continue;
                        }
                        let (sender, receiver) = mpsc::unbounded_channel::<Data>();
                        queues.insert(port, sender);
                        let handler = handler.clone();
                        let key = key.clone();
                        let token = token.clone();
                        tokio::spawn(async move {
                            start_one_port_forward(
                                handler,
                                port,
                                remote_host,
                                remote_port,
                                receiver,
                                &key,
                                &token,
                            )
                            .await;
                        });
                    }
                    Some(Data::RemovePortForward(port)) => {
                        if let Some(s) = queues.remove(&port) {
                            s.send(Data::Close).ok();
                        }
                    }
                    Some(Data::Close) => {
                        // Pass the close on before leaving: breaking alone drops the mappings
                        // with this runtime before they ever see it, so no KCP tunnel could
                        // tell its peer it is closing (see the wait below).
                        for s in queues.values() {
                            s.send(Data::Close).ok();
                        }
                        break;
                    }
                    Some(d) => {
                        for (_, s) in queues.iter() {
                            s.send(d.clone()).ok();
                        }
                    }
                    _ => {}
                }
            }
        } else {
            let port = handler.args[0].parse::<i32>().unwrap_or(0);
            if handler.args.len() != 3
                || handler.args[2].parse::<i32>().unwrap_or(0) <= 0
                || port <= 0
            {
                handler.on_error("Invalid arguments, usage:<br><br> rustdesk --port-forward remote-id listen-port remote-host remote-port");
            }
            let remote_host = handler.args[1].clone();
            let remote_port = handler.args[2].parse::<i32>().unwrap_or(0);
            start_one_port_forward(
                handler,
                port,
                remote_host,
                remote_port,
                receiver,
                &key,
                &token,
            )
            .await;
        }
        // Lets KCP tunnels tell their peers they are closing before this runtime is dropped.
        crate::port_forward::wait_for_tunnel_close_reasons().await;
        return;
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    let (peer, session_id) = {
        let lc = handler.lc.read().unwrap();
        (lc.get_id().to_owned(), lc.session_id)
    };
    let mut remote = Remote::new(handler, receiver, sender);
    let io = remote.io_loop(&key, &token, round);
    #[cfg(any(target_os = "android", target_os = "ios"))]
    let io = crate::client::reconnect_fast::mobile::track_session(&peer, session_id, round, io);
    io.await;
    let _ = remote.sync_jobs_status_to_local().await;
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
async fn start_one_port_forward<T: InvokeUiSession>(
    handler: Session<T>,
    port: i32,
    remote_host: String,
    remote_port: i32,
    receiver: mpsc::UnboundedReceiver<Data>,
    key: &str,
    token: &str,
) {
    if let Err(err) = crate::port_forward::listen(
        handler.get_id(),
        handler.password.clone(),
        port,
        handler.clone(),
        receiver,
        key,
        token,
        handler.lc.clone(),
        remote_host,
        remote_port,
    )
    .await
    {
        handler.on_error(&format!("Failed to listen on {}: {}", port, err));
    }
    log::info!("port forward (:{}) exit", port);
}

#[tokio::main(flavor = "current_thread")]
async fn send_note(url: String, id: String, sid: u64, note: String) {
    let body = serde_json::json!({ "id": id, "session_id": sid, "note": note });
    allow_err!(crate::post_request(url, body.to_string(), "").await);
}

#[cfg(test)]
mod text_clipboard_tests {
    use super::*;

    #[test]
    fn connection_round_state_tracks_logged_in_across_rounds_and_disconnect() {
        let mut state = ConnectionRoundState::default();
        assert!(!state.is_connected());
        assert!(!state.is_logged_in());

        let r1 = state.new_round();
        assert!(!state.set_logged_in(r1));
        assert!(!state.is_logged_in());

        assert!(state.set_connected(r1));
        assert!(state.is_connected());
        assert!(!state.is_logged_in());

        assert!(state.set_logged_in(r1));
        assert!(state.is_logged_in());

        let r2 = state.new_round();
        assert!(!state.is_logged_in());
        assert!(!state.set_disconnected(r1));
        assert!(!state.set_connected(r1));
        assert!(!state.is_connected());
        assert!(state.set_connected(r2));
        assert!(!state.set_logged_in(r1));
        assert!(state.set_logged_in(r2));
        assert!(state.is_logged_in());

        assert!(state.set_disconnected(r2));
        assert!(!state.is_logged_in());

        let r3 = state.new_round();
        assert!(state.set_connected(r3));
        assert!(state.set_logged_in(r3));
        state.mark_closed();
        assert!(!state.set_connected(r3));
        assert!(!state.is_logged_in());
        assert!(!state.set_logged_in(r3));
    }

    #[test]
    fn build_text_clipboard_message_respects_peer_version_platform_and_limits() {
        assert!(build_text_clipboard_message(String::new(), "1.4.0", "macOS").is_none());
        let oversized = "a".repeat(MAX_MOBILE_TEXT_CLIPBOARD_BYTES + 1);
        assert!(build_text_clipboard_message(oversized, "1.4.0", "macOS").is_none());

        let sample = "你好，KapiDesk 复制粘贴测试 🚀".to_owned();
        let modern = build_text_clipboard_message(sample.clone(), "1.3.8", "macOS").unwrap();
        match modern.union {
            Some(message::Union::MultiClipboards(mcb)) => {
                assert_eq!(mcb.clipboards.len(), 1);
                let cb = &mcb.clipboards[0];
                assert_eq!(cb.format.enum_value(), Ok(ClipboardFormat::Text));
                let raw = if cb.compress {
                    hbb_common::compress::decompress(&cb.content)
                } else {
                    cb.content.to_vec()
                };
                assert_eq!(String::from_utf8(raw).unwrap(), sample);
            }
            other => panic!("expected MultiClipboards for modern macOS peer, got {:?}", other),
        }

        let legacy = build_text_clipboard_message(sample.clone(), "1.2.9", "Windows").unwrap();
        assert!(matches!(legacy.union, Some(message::Union::Clipboard(_))));

        let ios_peer = build_text_clipboard_message(sample.clone(), "1.4.0", "iOS").unwrap();
        assert!(matches!(ios_peer.union, Some(message::Union::Clipboard(_))));

        let old_android = build_text_clipboard_message(sample.clone(), "1.3.2", "Android").unwrap();
        assert!(matches!(old_android.union, Some(message::Union::Clipboard(_))));

        let new_android = build_text_clipboard_message(sample, "1.3.3", "Android").unwrap();
        assert!(matches!(
            new_android.union,
            Some(message::Union::MultiClipboards(_))
        ));
    }

    #[cfg(any(
        feature = "flutter",
        not(any(target_os = "android", target_os = "ios"))
    ))]
    #[test]
    fn session_send_text_clipboard_enforces_login_and_permissions() {
        #[cfg(feature = "flutter")]
        type TestHandler = crate::flutter::FlutterHandler;
        #[cfg(not(feature = "flutter"))]
        type TestHandler = crate::ui::remote::SciterHandler;

        let (tx, mut rx) = mpsc::unbounded_channel::<Data>();
        let session: Session<TestHandler> = Session {
            server_keyboard_enabled: Arc::new(RwLock::new(true)),
            server_file_transfer_enabled: Arc::new(RwLock::new(true)),
            server_clipboard_enabled: Arc::new(RwLock::new(true)),
            ..Default::default()
        };
        *session.sender.write().unwrap() = Some(tx);
        session.lc.write().unwrap().peer_info = Some(PeerInfo {
            version: "1.4.0".to_owned(),
            platform: "macOS".to_owned(),
            ..Default::default()
        });

        // Not logged in yet (even after TCP transport connects).
        let r1 = session.connection_round_state.lock().unwrap().new_round();
        assert!(session.connection_round_state.lock().unwrap().set_connected(r1));
        assert!(!session.is_text_clipboard_ready());
        assert!(!session.send_text_clipboard("pre-login".to_owned()));
        assert_eq!(session.text_clipboard_sent_seq.load(Ordering::SeqCst), 0);
        assert!(rx.try_recv().is_err());

        // After PeerInfo login completes.
        assert!(session.connection_round_state.lock().unwrap().set_logged_in(r1));
        assert!(session.is_text_clipboard_ready());
        assert!(session.send_text_clipboard("hello 远程".to_owned()));
        assert_eq!(session.text_clipboard_sent_seq.load(Ordering::SeqCst), 1);
        match rx.try_recv().expect("expected outgoing clipboard message") {
            Data::Message(msg) => {
                assert!(matches!(msg.union, Some(message::Union::MultiClipboards(_))));
            }
            _ => panic!("expected Data::Message"),
        }

        // Disable clipboard blocks sends.
        session
            .lc
            .write()
            .unwrap()
            .set_disable_clipboard_for_test(true);
        assert!(!session.is_text_clipboard_ready());
        assert!(!session.send_text_clipboard("blocked".to_owned()));
        assert_eq!(session.text_clipboard_sent_seq.load(Ordering::SeqCst), 1);
        session
            .lc
            .write()
            .unwrap()
            .set_disable_clipboard_for_test(false);

        // View-only blocks sends.
        session.lc.write().unwrap().set_view_only_for_test(true);
        assert!(!session.is_text_clipboard_ready());
        assert!(!session.send_text_clipboard("blocked".to_owned()));
        session.lc.write().unwrap().set_view_only_for_test(false);

        // Server clipboard permission revoked blocks sends.
        *session.server_clipboard_enabled.write().unwrap() = false;
        assert!(!session.is_text_clipboard_ready());
        assert!(!session.send_text_clipboard("blocked".to_owned()));
        *session.server_clipboard_enabled.write().unwrap() = true;

        // File transfer sessions are not default remote sessions.
        session.lc.write().unwrap().conn_type = ConnType::FILE_TRANSFER;
        assert!(!session.is_text_clipboard_ready());
        assert!(!session.send_text_clipboard("blocked".to_owned()));
        session.lc.write().unwrap().conn_type = ConnType::DEFAULT_CONN;

        // New reconnect round resets readiness until logged in again.
        let _r2 = session.connection_round_state.lock().unwrap().new_round();
        assert!(!session.is_text_clipboard_ready());
        assert!(!session.send_text_clipboard("reconnecting".to_owned()));
        assert_eq!(session.text_clipboard_sent_seq.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn swap_modifier_key_preserves_legacy_chars_and_right_modifiers() {
        // Legacy mode: ASCII '7' (55 == kVK_Command), ';' (59 == kVK_Control),
        // '6' (54 == kVK_RightCommand), '>' (62 == kVK_RightControl) must NEVER
        // be corrupted by macOS keycode-table remapping.
        for ch in ['7', ';', '6', '>'] {
            let mut evt = KeyEvent::new();
            evt.mode = KeyboardMode::Legacy.into();
            evt.set_chr(ch as u32);
            evt.modifiers = vec![
                hbb_common::protobuf::EnumOrUnknown::new(ControlKey::Control),
                hbb_common::protobuf::EnumOrUnknown::new(ControlKey::RControl),
            ];
            apply_swap_modifier_key(&mut evt, "Mac OS");
            assert_eq!(evt.chr(), ch as u32, "Legacy char '{ch}' must stay intact");
            assert_eq!(
                evt.modifiers
                    .iter()
                    .map(|m| m.enum_value_or_default())
                    .collect::<Vec<_>>(),
                vec![ControlKey::Meta, ControlKey::Meta]
            );
        }

        // ControlKey union preserves right-hand modifier identity symmetrically.
        let mut rctrl_evt = KeyEvent::new();
        rctrl_evt.set_control_key(ControlKey::RControl);
        apply_swap_modifier_key(&mut rctrl_evt, "Mac OS");
        assert_eq!(rctrl_evt.control_key(), ControlKey::RWin);
        apply_swap_modifier_key(&mut rctrl_evt, "Mac OS");
        assert_eq!(rctrl_evt.control_key(), ControlKey::RControl);

        // Map mode for macOS: left/right Control <-> left/right Command swap symmetrically.
        let kvk_lctrl = rdev::macos_keycode_from_key(rdev::Key::ControlLeft).unwrap() as u32;
        let kvk_lcmd = rdev::macos_keycode_from_key(rdev::Key::MetaLeft).unwrap() as u32;
        let kvk_rctrl = rdev::macos_keycode_from_key(rdev::Key::ControlRight).unwrap() as u32;
        let kvk_rcmd = rdev::macos_keycode_from_key(rdev::Key::MetaRight).unwrap() as u32;

        let mut lctrl = KeyEvent::new();
        lctrl.mode = KeyboardMode::Map.into();
        lctrl.set_chr(kvk_lctrl);
        apply_swap_modifier_key(&mut lctrl, "Mac OS");
        assert_eq!(lctrl.chr(), kvk_lcmd);

        let mut rctrl = KeyEvent::new();
        rctrl.mode = KeyboardMode::Map.into();
        rctrl.set_chr(kvk_rctrl);
        apply_swap_modifier_key(&mut rctrl, "Mac OS");
        assert_eq!(rctrl.chr(), kvk_rcmd);

        let mut rcmd = KeyEvent::new();
        rcmd.mode = KeyboardMode::Map.into();
        rcmd.set_chr(kvk_rcmd);
        apply_swap_modifier_key(&mut rcmd, "Mac OS");
        assert_eq!(rcmd.chr(), kvk_rctrl);
    }

    #[test]
    fn connection_round_state_tracks_silent_handover_eligibility_across_rounds() {
        let mut state = ConnectionRoundState::default();
        let r1 = state.new_round();
        assert!(!state.is_silent_handover_eligible());
        assert!(state.set_connected(r1));
        assert!(!state.set_silent_handover_eligible(r1, true));
        assert!(state.set_logged_in(r1));
        assert!(!state.is_silent_handover_eligible());
        assert!(state.set_silent_handover_eligible(r1, true));
        assert!(state.is_silent_handover_eligible());

        // Starting round 2 immediately supersedes round 1 and resets eligibility.
        let r2 = state.new_round();
        assert!(state.is_round_gt(r1));
        assert!(!state.is_round_gt(r2));
        assert!(!state.is_silent_handover_eligible());
        assert!(!state.set_silent_handover_eligible(r1, true));

        assert!(state.set_connected(r2));
        assert!(state.set_logged_in(r2));
        assert!(state.set_silent_handover_eligible(r2, true));
        assert!(state.is_silent_handover_eligible());

        // Disconnect or close clears eligibility immediately.
        assert!(state.set_disconnected(r2));
        assert!(!state.is_silent_handover_eligible());
        state.mark_closed();
        assert!(!state.is_silent_handover_eligible());
    }

    #[cfg(any(
        feature = "flutter",
        not(any(target_os = "android", target_os = "ios"))
    ))]
    #[test]
    fn install_sender_for_round_blocks_stale_round_overwrite_and_preserves_live_input_channel() {
        #[cfg(feature = "flutter")]
        type TestHandler = crate::flutter::FlutterHandler;
        #[cfg(not(feature = "flutter"))]
        type TestHandler = crate::ui::remote::SciterHandler;

        let session: Session<TestHandler> = Session::default();
        let r1 = session.connection_round_state.lock().unwrap().new_round();
        let r2 = session.connection_round_state.lock().unwrap().new_round();

        let (tx2, mut rx2) = mpsc::unbounded_channel::<Data>();
        assert!(session.install_sender_for_round(r2, tx2));

        // A delayed older round entering io_loop after round 2 must NOT overwrite
        // `session.sender` with a dead channel whose receiver will be dropped.
        let (tx1, rx1) = mpsc::unbounded_channel::<Data>();
        assert!(!session.install_sender_for_round(r1, tx1));
        drop(rx1);

        session.send(Data::Close);
        assert!(matches!(rx2.try_recv(), Ok(Data::Close)));

        // Closed sessions must also refuse sender installation.
        session.close();
        let (tx3, _rx3) = mpsc::unbounded_channel::<Data>();
        assert!(!session.install_sender_for_round(r2, tx3));
    }

    #[cfg(any(
        feature = "flutter",
        not(any(target_os = "android", target_os = "ios"))
    ))]
    #[test]
    fn start_initial_round_tracks_thread_so_first_reconnect_guards_connecting_and_closes_prev() {
        #[cfg(feature = "flutter")]
        type TestHandler = crate::flutter::FlutterHandler;
        #[cfg(not(feature = "flutter"))]
        type TestHandler = crate::ui::remote::SciterHandler;

        let session: Session<TestHandler> = Session::default();
        let mut spawned_rounds = Vec::new();
        let r1 = session
            .start_initial_round_with(|_, round| {
                spawned_rounds.push(round);
                std::thread::spawn(|| {})
            })
            .expect("initial round should start");
        assert_eq!(r1, 1);
        assert_eq!(spawned_rounds, vec![1]);
        assert!(session.thread.lock().unwrap().is_some());

        // While round 1 is still Connecting, reconnect must be ignored (no concurrent round)
        // and must NOT arm drop_frames_until_peer_info via on_reconnect_started.
        let mut reconnect_spawned = false;
        assert!(!session.reconnect_with(false, |_, _| {
            reconnect_spawned = true;
            std::thread::spawn(|| {})
        }));
        assert!(!reconnect_spawned);
        #[cfg(feature = "flutter")]
        assert!(!session
            .ui_handler
            .drop_frames_until_peer_info
            .load(Ordering::Acquire));
        assert_eq!(
            session.connection_round_state.lock().unwrap().current_round(),
            r1
        );

        // Once round 1 is Connected, reconnect must advance round, send Data::Close to round 1,
        // and invoke on_reconnect_started() to reset decoder/frame gate for the new round.
        let (tx1, mut rx1) = mpsc::unbounded_channel::<Data>();
        assert!(session.install_sender_for_round(r1, tx1));
        assert!(session
            .connection_round_state
            .lock()
            .unwrap()
            .set_connected(r1));

        let mut r2_seen = None;
        assert!(session.reconnect_with(false, |_, round| {
            r2_seen = Some(round);
            std::thread::spawn(|| {})
        }));
        assert_eq!(r2_seen, Some(2));
        assert!(matches!(rx1.try_recv(), Ok(Data::Close)));
        #[cfg(feature = "flutter")]
        assert!(session
            .ui_handler
            .drop_frames_until_peer_info
            .load(Ordering::Acquire));

        // Reconnect while round 2 is Connecting must also be ignored without re-arming reset.
        #[cfg(feature = "flutter")]
        session
            .ui_handler
            .drop_frames_until_peer_info
            .store(false, Ordering::Release);
        assert!(!session.reconnect_with(false, |_, _| {
            panic!("reconnect must not spawn while already Connecting");
        }));
        #[cfg(feature = "flutter")]
        assert!(!session
            .ui_handler
            .drop_frames_until_peer_info
            .load(Ordering::Acquire));

        // After session is closed, reconnect must return false.
        session.close();
        assert!(!session.reconnect_with(false, |_, _| {
            panic!("reconnect must not spawn after close");
        }));
    }

    #[test]
    fn resolve_rendezvous_token_prefers_access_token_and_falls_back_to_assist_token() {
        assert_eq!(
            resolve_rendezvous_token_from("emp-tok", "guest-tok"),
            "emp-tok"
        );
        assert_eq!(
            resolve_rendezvous_token_from("  ", " guest-tok "),
            "guest-tok"
        );
        assert_eq!(resolve_rendezvous_token_from("", ""), "");
    }
}

//! Pure-headless macOS MachServices / XPC local control-plane bridge.
//!
//! On macOS, wraps `<xpc/xpc.h>` (`libSystem.B.dylib` only — zero AppKit,
//! Cocoa, Foundation, or Flutter dependencies) to provide:
//! 1. In-kernel `MachServices` local control plane (`work.kapi.kapidesk.agent`
//!    and `work.kapi.kapidesk.daemon`) that remains 100% functional even when
//!    `/tmp` is read-only or the disk has 0 free bytes (`ENOSPC`).
//! 2. Anonymous in-kernel `socketpair(AF_UNIX, SOCK_STREAM)` fd transfer over
//!    XPC (`xpc_dictionary_set_fd` / `xpc_dictionary_dup_fd`) so existing
//!    `tokio::net::UnixStream` IPC clients/servers work with zero `/tmp` paths.
//! 3. Lightweight JSON RPCs (optionally carrying a pre-connected session fd over
//!    XPC, avoiding any exposed loopback listening port!) for tray status
//!    subscription and on-demand media worker session handoff.
//!
//! On non-macOS platforms, compiles to lightweight stubs so shared cross-platform
//! crates (`kapidesk-windows`, Linux, mobile) keep Rust 1.75 MSRV compatibility.

use serde::{Deserialize, Serialize};
use std::io;

/// MachService registered by the root LaunchDaemon (`daemon.plist`).
pub const MACH_SERVICE_DAEMON: &str = "work.kapi.kapidesk.daemon";
/// MachService registered by the headless user LaunchAgent (`agent.plist`).
pub const MACH_SERVICE_AGENT: &str = "work.kapi.kapidesk.agent";

/// Environment override used in isolated integration tests so a test agent can
/// bind a non-production MachService name without disturbing an active install.
pub const ENV_AGENT_MACH_SERVICE: &str = "KAPIDESK_AGENT_MACH_SERVICE";
pub const ENV_DAEMON_MACH_SERVICE: &str = "KAPIDESK_DAEMON_MACH_SERVICE";

pub fn active_agent_mach_service() -> String {
    std::env::var(ENV_AGENT_MACH_SERVICE)
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| MACH_SERVICE_AGENT.to_owned())
}

pub fn active_daemon_mach_service() -> String {
    std::env::var(ENV_DAEMON_MACH_SERVICE)
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| MACH_SERVICE_DAEMON.to_owned())
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ActiveSessionSnapshot {
    pub conn_id: i32,
    pub state: String,
    pub controller_name: String,
    pub controller_peer_id: String,
    pub controller_platform: String,
    pub actor_name: String,
    pub peer_addr: String,
    pub transport: String,
    pub view_only: bool,
    pub co_connect: bool,
    pub privacy_active: bool,
    pub connected_at_epoch_secs: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AgentStatus {
    pub agent_pid: u32,
    pub online_state: i64,
    pub key_confirmed: bool,
    pub active_sessions: usize,
    #[serde(default)]
    pub sessions: Vec<ActiveSessionSnapshot>,
    pub media_worker_pid: Option<u32>,
    pub app_name: String,
    pub stop_service: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SessionHandoffDescriptor {
    pub session_id: String,
    pub peer_addr: String,
    pub secure: bool,
    pub is_kcp: bool,
    pub webrtc_dtls_fingerprint: Option<String>,
    /// Base64-encoded protobuf `ControlPermissions` (if present).
    pub control_permissions_b64: Option<String>,
    /// Base64-encoded protobuf `ControlledContext` (if present).
    pub controlled_context_b64: Option<String>,
    /// Active one-time temporary password owned by `kapidesk-agent` so the
    /// on-demand `--media-worker` verifies the exact password displayed in GUI.
    #[serde(default)]
    pub temporary_password: Option<String>,
    /// Authoritative JSON snapshot of `(Config, Config2)` from `kapidesk-agent`
    /// so `--media-worker` immediately enforces rotated permanent passwords,
    /// salts, 2FA, keypairs, and security options on every session.
    #[serde(default)]
    pub sync_config_json: Option<String>,
    /// Monotonic config revision in `kapidesk-agent` at handoff time so the
    /// worker only pulls subsequent live config reloads.
    #[serde(default)]
    pub config_gen: u64,
    /// Monotonic temporary-password generation so concurrent handoffs never
    /// roll back a rotated one-time password.
    #[serde(default)]
    pub temp_password_gen: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorkerConfigReload {
    pub config_gen: u64,
    #[serde(default)]
    pub temp_password_gen: u64,
    /// Authoritative JSON snapshot of `(Config, Config2)` so `--media-worker`
    /// never clobbers `RustDesk2.toml` with a half-stale in-memory `Config2`.
    #[serde(default)]
    pub sync_config_json: Option<String>,
    /// Current `voice-call-input` setting (`""` explicitly clears device selection).
    #[serde(default)]
    pub voice_call_input: String,
    #[serde(default)]
    pub temporary_password: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "method", content = "params")]
pub enum XpcRpcRequest {
    Status,
    TrayPanelShown,
    DisconnectSession {
        conn_id: i32,
    },
    DisconnectAllSessions,
    StopService,
    WorkerHello {
        worker_pid: u32,
    },
    WorkerSessionCount {
        worker_pid: u32,
        active_sessions: usize,
        #[serde(default)]
        remote_video_sessions: Option<usize>,
    },
    WorkerPullSession {
        worker_pid: u32,
        wait_ms: u64,
        #[serde(default)]
        last_config_gen: u64,
    },
    WorkerTempPasswordRotated {
        worker_pid: u32,
        new_password: String,
    },
    WorkerRuntimeState {
        worker_pid: u32,
        mouse_move_time: i64,
        click_time: i64,
        remote_modify_perm: Option<bool>,
        remote_video_sessions: usize,
    },
    WorkerKeyUnconfirmed {
        worker_pid: u32,
    },
    /// Direction 1: Mac A `--media-worker` claims an outbound SwitchSides UUID
    /// registered earlier by Mac A's GUI (`Data::SwitchSidesRequest`).
    WorkerClaimOutboundSwitchSides {
        worker_pid: u32,
        id: String,
        uuid: String,
    },
    /// Direction 2: Mac B `--media-worker` registers a pending SwitchSides UUID
    /// into `kapidesk-agent` before spawning Mac B's GUI with `--switch_uuid`.
    WorkerInsertPendingSwitchSides {
        worker_pid: u32,
        id: String,
        uuid: String,
    },
    /// Periodic liveness heartbeat pushed UP from `kapidesk-agent`'s dedicated
    /// heartbeat runtime to root `kapidesk-daemon` (`work.kapi.kapidesk.daemon`).
    AgentHeartbeat {
        agent_pid: u32,
        console_uid: u32,
        event_loop_seq: u64,
        online_state: i64,
        active_sessions: usize,
        #[serde(default)]
        stop_service: bool,
    },
    Ping,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", content = "data")]
pub enum XpcRpcResponse {
    Status(AgentStatus),
    Ack { ok: bool, message: String },
    SessionHandoff(Option<SessionHandoffDescriptor>),
    ConfigReload(WorkerConfigReload),
    TempPasswordSynced { temp_password_gen: u64 },
    BoolResult { allowed: bool },
    Pong { agent_pid: u32 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PeerCredentials {
    pub euid: u32,
    pub pid: i32,
}

#[cfg(target_os = "macos")]
mod macos_impl {
    use super::*;
    use std::ffi::{c_char, c_int, c_void, CStr, CString};
    use std::os::unix::io::{FromRawFd, IntoRawFd, OwnedFd, RawFd};
    use std::os::unix::net::UnixStream;
    use std::sync::Arc;

    type OpenIpcCb = extern "C" fn(*mut c_void, u32, i32, *mut c_int) -> c_int;
    type RpcCb = extern "C" fn(
        *mut c_void,
        u32,
        i32,
        *const c_char,
        *mut *mut c_char,
        *mut c_int,
    ) -> c_int;
    type DropCtxCb = extern "C" fn(*mut c_void);

    extern "C" {
        fn kapi_xpc_server_start(
            service_name: *const c_char,
            is_anonymous: c_int,
            open_ipc_cb: Option<OpenIpcCb>,
            rpc_cb: Option<RpcCb>,
            drop_ctx_cb: Option<DropCtxCb>,
            ctx: *mut c_void,
        ) -> *mut c_void;
        fn kapi_xpc_server_copy_endpoint(server_handle: *mut c_void) -> *mut c_void;
        fn kapi_xpc_server_is_alive(server_handle: *mut c_void) -> c_int;
        fn kapi_xpc_endpoint_release(endpoint: *mut c_void);
        fn kapi_xpc_server_stop(server_handle: *mut c_void);

        fn kapi_xpc_client_open_ipc(
            service_name: *const c_char,
            endpoint: *mut c_void,
            privileged: c_int,
            require_root_server: c_int,
            timeout_ms: u64,
            out_fd: *mut c_int,
        ) -> c_int;

        fn kapi_xpc_client_rpc(
            service_name: *const c_char,
            endpoint: *mut c_void,
            privileged: c_int,
            require_root_server: c_int,
            req_json: *const c_char,
            timeout_ms: u64,
            out_reply_json: *mut *mut c_char,
            out_fd: *mut c_int,
        ) -> c_int;

        fn kapi_xpc_free_string(s: *mut c_char);
        fn kapi_xpc_alloc_string(s: *const c_char, len: usize) -> *mut c_char;
        fn kapi_xpc_create_socketpair(out_server_fd: *mut c_int, out_client_fd: *mut c_int)
            -> c_int;
    }

    pub struct XpcRpcReply {
        pub response: XpcRpcResponse,
        pub transferred_fd: Option<OwnedFd>,
    }

    impl XpcRpcReply {
        pub fn json_only(response: XpcRpcResponse) -> Self {
            Self {
                response,
                transferred_fd: None,
            }
        }

        pub fn with_fd(response: XpcRpcResponse, fd: OwnedFd) -> Self {
            Self {
                response,
                transferred_fd: Some(fd),
            }
        }
    }

    pub trait XpcServerHandler: Send + Sync + 'static {
        /// Validates peer credentials and accepts the server half of a newly
        /// created anonymous `socketpair(AF_UNIX, SOCK_STREAM)`.
        fn on_open_ipc(&self, peer: PeerCredentials, server_stream: UnixStream) -> bool;

        /// Handles a JSON RPC request from an XPC client, optionally returning
        /// an `OwnedFd` to be transferred over XPC to the caller.
        fn on_rpc(&self, peer: PeerCredentials, req: XpcRpcRequest) -> Result<XpcRpcReply, String>;
    }

    struct CallbackContext {
        handler: Arc<dyn XpcServerHandler>,
    }

    extern "C" fn open_ipc_trampoline(
        ctx: *mut c_void,
        peer_euid: u32,
        peer_pid: i32,
        out_client_fd: *mut c_int,
    ) -> c_int {
        if ctx.is_null() || out_client_fd.is_null() {
            return libc::EINVAL;
        }
        let result = std::panic::catch_unwind(|| {
            let cb_ctx = unsafe { &*(ctx as *const CallbackContext) };
            let mut server_fd: c_int = -1;
            let mut client_fd: c_int = -1;
            let rc = unsafe { kapi_xpc_create_socketpair(&mut server_fd, &mut client_fd) };
            if rc != 0 || server_fd < 0 || client_fd < 0 {
                return if rc != 0 { rc } else { libc::EIO };
            }
            // Wrap both fds in RAII owners immediately so unwind can never leak.
            let server_stream = unsafe { UnixStream::from_raw_fd(server_fd) };
            let client_owned = unsafe { OwnedFd::from_raw_fd(client_fd) };
            let peer = PeerCredentials {
                euid: peer_euid,
                pid: peer_pid,
            };
            if cb_ctx.handler.on_open_ipc(peer, server_stream) {
                unsafe {
                    *out_client_fd = client_owned.into_raw_fd();
                }
                0
            } else {
                drop(client_owned);
                libc::EACCES
            }
        });
        result.unwrap_or(libc::EIO)
    }

    extern "C" fn rpc_trampoline(
        ctx: *mut c_void,
        peer_euid: u32,
        peer_pid: i32,
        req_json: *const c_char,
        out_reply_json: *mut *mut c_char,
        out_fd: *mut c_int,
    ) -> c_int {
        if ctx.is_null() || req_json.is_null() || out_reply_json.is_null() || out_fd.is_null() {
            return libc::EINVAL;
        }
        unsafe {
            *out_fd = -1;
        }
        let result = std::panic::catch_unwind(|| {
            let cb_ctx = unsafe { &*(ctx as *const CallbackContext) };
            let req_str = match unsafe { CStr::from_ptr(req_json) }.to_str() {
                Ok(s) => s,
                Err(_) => return libc::EINVAL,
            };
            let req: XpcRpcRequest = match serde_json::from_str(req_str) {
                Ok(r) => r,
                Err(err) => {
                    let msg = format!("invalid rpc json: {err}");
                    let ptr = unsafe {
                        kapi_xpc_alloc_string(msg.as_ptr() as *const c_char, msg.len())
                    };
                    unsafe {
                        *out_reply_json = ptr;
                    }
                    return libc::EINVAL;
                }
            };
            let peer = PeerCredentials {
                euid: peer_euid,
                pid: peer_pid,
            };
            match cb_ctx.handler.on_rpc(peer, req) {
                Ok(reply) => match serde_json::to_string(&reply.response) {
                    Ok(json) => {
                        let ptr = unsafe {
                            kapi_xpc_alloc_string(json.as_ptr() as *const c_char, json.len())
                        };
                        if ptr.is_null() {
                            return libc::ENOMEM;
                        }
                        unsafe {
                            *out_reply_json = ptr;
                            if let Some(fd) = reply.transferred_fd {
                                *out_fd = fd.into_raw_fd();
                            }
                        }
                        0
                    }
                    Err(_) => libc::EIO,
                },
                Err(err_msg) => {
                    let ptr = unsafe {
                        kapi_xpc_alloc_string(err_msg.as_ptr() as *const c_char, err_msg.len())
                    };
                    unsafe {
                        *out_reply_json = ptr;
                    }
                    libc::EACCES
                }
            }
        });
        result.unwrap_or(libc::EIO)
    }

    extern "C" fn drop_ctx_trampoline(ctx: *mut c_void) {
        if !ctx.is_null() {
            unsafe {
                drop(Box::from_raw(ctx as *mut CallbackContext));
            }
        }
    }

    pub struct XpcEndpoint {
        ptr: *mut c_void,
    }

    unsafe impl Send for XpcEndpoint {}
    unsafe impl Sync for XpcEndpoint {}

    impl Drop for XpcEndpoint {
        fn drop(&mut self) {
            if !self.ptr.is_null() {
                unsafe { kapi_xpc_endpoint_release(self.ptr) };
                self.ptr = std::ptr::null_mut();
            }
        }
    }

    pub struct XpcMachServer {
        handle: *mut c_void,
    }

    unsafe impl Send for XpcMachServer {}
    unsafe impl Sync for XpcMachServer {}

    impl XpcMachServer {
        pub fn start_mach_service(
            service_name: &str,
            handler: Arc<dyn XpcServerHandler>,
        ) -> io::Result<Self> {
            let c_name = CString::new(service_name)
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid service name"))?;
            let ctx = Box::into_raw(Box::new(CallbackContext { handler })) as *mut c_void;
            let handle = unsafe {
                kapi_xpc_server_start(
                    c_name.as_ptr(),
                    0,
                    Some(open_ipc_trampoline),
                    Some(rpc_trampoline),
                    Some(drop_ctx_trampoline),
                    ctx,
                )
            };
            if handle.is_null() {
                unsafe { drop(Box::from_raw(ctx as *mut CallbackContext)) };
                return Err(io::Error::new(
                    io::ErrorKind::Other,
                    format!("failed to start XPC MachService '{service_name}'"),
                ));
            }
            Ok(Self { handle })
        }

        pub fn start_anonymous(handler: Arc<dyn XpcServerHandler>) -> io::Result<Self> {
            let ctx = Box::into_raw(Box::new(CallbackContext { handler })) as *mut c_void;
            let handle = unsafe {
                kapi_xpc_server_start(
                    std::ptr::null(),
                    1,
                    Some(open_ipc_trampoline),
                    Some(rpc_trampoline),
                    Some(drop_ctx_trampoline),
                    ctx,
                )
            };
            if handle.is_null() {
                unsafe { drop(Box::from_raw(ctx as *mut CallbackContext)) };
                return Err(io::Error::new(
                    io::ErrorKind::Other,
                    "failed to start anonymous XPC server",
                ));
            }
            Ok(Self { handle })
        }

        pub fn copy_endpoint(&self) -> io::Result<XpcEndpoint> {
            let ptr = unsafe { kapi_xpc_server_copy_endpoint(self.handle) };
            if ptr.is_null() {
                return Err(io::Error::new(
                    io::ErrorKind::Other,
                    "failed to create XPC endpoint",
                ));
            }
            Ok(XpcEndpoint { ptr })
        }

        /// Returns `true` iff the underlying XPC listener has NOT received
        /// `XPC_ERROR_CONNECTION_INVALID` or been stopped.
        pub fn is_alive(&self) -> bool {
            !self.handle.is_null() && unsafe { kapi_xpc_server_is_alive(self.handle) != 0 }
        }
    }

    impl Drop for XpcMachServer {
        fn drop(&mut self) {
            if !self.handle.is_null() {
                unsafe { kapi_xpc_server_stop(self.handle) };
                self.handle = std::ptr::null_mut();
            }
        }
    }

    pub fn open_ipc_stream(
        service_name: &str,
        privileged_daemon: bool,
        timeout_ms: u64,
    ) -> io::Result<UnixStream> {
        let c_name = CString::new(service_name)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid service name"))?;
        let mut fd: c_int = -1;
        let rc = unsafe {
            kapi_xpc_client_open_ipc(
                c_name.as_ptr(),
                std::ptr::null_mut(),
                if privileged_daemon { 1 } else { 0 },
                if privileged_daemon { 1 } else { 0 },
                timeout_ms,
                &mut fd,
            )
        };
        if rc != 0 || fd < 0 {
            return Err(io::Error::from_raw_os_error(if rc != 0 { rc } else { libc::EIO }));
        }
        Ok(unsafe { UnixStream::from_raw_fd(fd as RawFd) })
    }

    pub fn open_ipc_stream_endpoint(
        endpoint: &XpcEndpoint,
        timeout_ms: u64,
    ) -> io::Result<UnixStream> {
        let mut fd: c_int = -1;
        let rc = unsafe {
            kapi_xpc_client_open_ipc(
                std::ptr::null(),
                endpoint.ptr,
                0,
                0,
                timeout_ms,
                &mut fd,
            )
        };
        if rc != 0 || fd < 0 {
            return Err(io::Error::from_raw_os_error(if rc != 0 { rc } else { libc::EIO }));
        }
        Ok(unsafe { UnixStream::from_raw_fd(fd as RawFd) })
    }

    pub fn send_rpc(
        service_name: &str,
        privileged_daemon: bool,
        req: &XpcRpcRequest,
        timeout_ms: u64,
    ) -> io::Result<XpcRpcResponse> {
        send_rpc_with_fd(service_name, privileged_daemon, req, timeout_ms).map(|(r, _)| r)
    }

    pub fn send_rpc_with_fd(
        service_name: &str,
        privileged_daemon: bool,
        req: &XpcRpcRequest,
        timeout_ms: u64,
    ) -> io::Result<(XpcRpcResponse, Option<OwnedFd>)> {
        let c_name = CString::new(service_name)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid service name"))?;
        let req_json = serde_json::to_string(req)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
        let c_req = CString::new(req_json)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "nul in rpc json"))?;
        let mut reply_ptr: *mut c_char = std::ptr::null_mut();
        let mut out_fd: c_int = -1;
        let rc = unsafe {
            kapi_xpc_client_rpc(
                c_name.as_ptr(),
                std::ptr::null_mut(),
                if privileged_daemon { 1 } else { 0 },
                if privileged_daemon { 1 } else { 0 },
                c_req.as_ptr(),
                timeout_ms,
                &mut reply_ptr,
                &mut out_fd,
            )
        };
        let resp = parse_rpc_reply(rc, reply_ptr);
        let fd = if out_fd >= 0 {
            Some(unsafe { OwnedFd::from_raw_fd(out_fd as RawFd) })
        } else {
            None
        };
        resp.map(|r| (r, fd))
    }

    pub fn send_rpc_endpoint(
        endpoint: &XpcEndpoint,
        req: &XpcRpcRequest,
        timeout_ms: u64,
    ) -> io::Result<XpcRpcResponse> {
        send_rpc_endpoint_with_fd(endpoint, req, timeout_ms).map(|(r, _)| r)
    }

    pub fn send_rpc_endpoint_with_fd(
        endpoint: &XpcEndpoint,
        req: &XpcRpcRequest,
        timeout_ms: u64,
    ) -> io::Result<(XpcRpcResponse, Option<OwnedFd>)> {
        let req_json = serde_json::to_string(req)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
        let c_req = CString::new(req_json)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "nul in rpc json"))?;
        let mut reply_ptr: *mut c_char = std::ptr::null_mut();
        let mut out_fd: c_int = -1;
        let rc = unsafe {
            kapi_xpc_client_rpc(
                std::ptr::null(),
                endpoint.ptr,
                0,
                0,
                c_req.as_ptr(),
                timeout_ms,
                &mut reply_ptr,
                &mut out_fd,
            )
        };
        let resp = parse_rpc_reply(rc, reply_ptr);
        let fd = if out_fd >= 0 {
            Some(unsafe { OwnedFd::from_raw_fd(out_fd as RawFd) })
        } else {
            None
        };
        resp.map(|r| (r, fd))
    }

    fn parse_rpc_reply(rc: c_int, reply_ptr: *mut c_char) -> io::Result<XpcRpcResponse> {
        let reply_str = if !reply_ptr.is_null() {
            let s = unsafe { CStr::from_ptr(reply_ptr) }.to_string_lossy().into_owned();
            unsafe { kapi_xpc_free_string(reply_ptr) };
            Some(s)
        } else {
            None
        };
        if rc != 0 {
            let msg = reply_str.unwrap_or_else(|| format!("xpc rpc failed (errno={rc})"));
            return Err(io::Error::new(
                io::Error::from_raw_os_error(rc).kind(),
                msg,
            ));
        }
        let body = reply_str
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "empty xpc rpc reply"))?;
        serde_json::from_str(&body)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("invalid rpc reply: {e}")))
    }

    pub fn is_supported() -> bool {
        true
    }
}

#[cfg(not(target_os = "macos"))]
mod stub_impl {
    use super::*;

    pub fn is_supported() -> bool {
        false
    }

    pub fn send_rpc(
        _service_name: &str,
        _privileged_daemon: bool,
        _req: &XpcRpcRequest,
        _timeout_ms: u64,
    ) -> io::Result<XpcRpcResponse> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "MachServices/XPC is only available on macOS",
        ))
    }
}

#[cfg(target_os = "macos")]
pub use macos_impl::*;
#[cfg(not(target_os = "macos"))]
pub use stub_impl::*;

#[cfg(test)]
mod serde_tests {
    use super::*;

    #[test]
    fn tray_panel_shown_round_trips_without_parameters() {
        let json = serde_json::to_string(&XpcRpcRequest::TrayPanelShown).unwrap();
        assert_eq!(json, r#"{"method":"TrayPanelShown"}"#);
        assert!(matches!(
            serde_json::from_str(&json).unwrap(),
            XpcRpcRequest::TrayPanelShown
        ));
    }

    #[test]
    fn agent_status_accepts_legacy_payload_and_round_trips_controllers() {
        let mut status: AgentStatus = serde_json::from_str(
            r#"{"agent_pid":10,"online_state":1,"key_confirmed":true,"active_sessions":2,
        "media_worker_pid":null,"app_name":"KapiDesk","stop_service":false}"#,
        )
        .unwrap();
        assert!(status.sessions.is_empty());
        for conn_id in [7, 11] {
            status.sessions.push(ActiveSessionSnapshot {
                conn_id,
                state: "controlling".into(),
                controller_name: format!("设备 {conn_id}"),
                controller_peer_id: conn_id.to_string(),
                controller_platform: "iOS".into(),
                actor_name: "Mi".into(),
                peer_addr: "192.0.2.1:1234".into(),
                transport: "udp_relay".into(),
                view_only: false,
                co_connect: conn_id == 11,
                privacy_active: conn_id == 7,
                connected_at_epoch_secs: 42,
            });
        }
        let json = serde_json::to_vec(&status).unwrap();
        assert_eq!(
            serde_json::from_slice::<AgentStatus>(&json).unwrap(),
            status
        );
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::os::unix::net::UnixStream;
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    struct EchoHandler {
        streams: Mutex<Vec<(PeerCredentials, UnixStream)>>,
    }

    impl XpcServerHandler for EchoHandler {
        fn on_open_ipc(&self, peer: PeerCredentials, mut server_stream: UnixStream) -> bool {
            let _ = server_stream.set_nonblocking(false);
            let _ = server_stream.set_read_timeout(Some(Duration::from_secs(2)));
            std::thread::spawn(move || {
                let mut buf = [0u8; 64];
                if let Ok(n) = server_stream.read(&mut buf) {
                    let _ = server_stream.write_all(&buf[..n]);
                }
            });
            self.streams
                .lock()
                .unwrap()
                .push((peer, UnixStream::pair().unwrap().0));
            true
        }

        fn on_rpc(
            &self,
            peer: PeerCredentials,
            req: XpcRpcRequest,
        ) -> Result<XpcRpcReply, String> {
            assert_eq!(peer.pid, std::process::id() as i32);
            match req {
                XpcRpcRequest::Ping => Ok(XpcRpcReply::json_only(XpcRpcResponse::Pong {
                    agent_pid: std::process::id(),
                })),
                XpcRpcRequest::Status => Ok(XpcRpcReply::json_only(XpcRpcResponse::Status(
                    AgentStatus {
                        agent_pid: std::process::id(),
                        online_state: 1,
                        key_confirmed: true,
                        active_sessions: 2,
                        sessions: Vec::new(),
                        media_worker_pid: Some(4242),
                        app_name: "KapiDesk".to_owned(),
                        stop_service: false,
                    },
                ))),
                XpcRpcRequest::TrayPanelShown => Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                    ok: true,
                    message: "shown".into(),
                })),
                XpcRpcRequest::DisconnectSession { conn_id } => {
                    Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                        ok: true,
                        message: conn_id.to_string(),
                    }))
                }
                XpcRpcRequest::DisconnectAllSessions => {
                    Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                        ok: true,
                        message: "all".into(),
                    }))
                }
                _ => Err("unsupported".to_owned()),
            }
        }
    }

    #[test]
    fn anonymous_xpc_acknowledges_panel_and_disconnect_requests() {
        let server = XpcMachServer::start_anonymous(Arc::new(EchoHandler {
            streams: Mutex::new(Vec::new()),
        }))
        .unwrap();
        let endpoint = server.copy_endpoint().unwrap();
        for (request, expected) in [
            (XpcRpcRequest::TrayPanelShown, "shown"),
            (XpcRpcRequest::DisconnectSession { conn_id: 42 }, "42"),
            (XpcRpcRequest::DisconnectAllSessions, "all"),
        ] {
            assert!(matches!(
                send_rpc_endpoint(&endpoint, &request, 2000).unwrap(),
                XpcRpcResponse::Ack { ok: true, message } if message == expected
            ));
        }
    }

    #[test]
    fn anonymous_xpc_passes_socketpair_fd_and_handles_json_rpc_without_tmp() {
        let handler = Arc::new(EchoHandler {
            streams: Mutex::new(Vec::new()),
        });
        let server = XpcMachServer::start_anonymous(handler.clone()).unwrap();
        let endpoint = server.copy_endpoint().unwrap();

        let pong = send_rpc_endpoint(&endpoint, &XpcRpcRequest::Ping, 2000).unwrap();
        match pong {
            XpcRpcResponse::Pong { agent_pid } => assert_eq!(agent_pid, std::process::id()),
            other => panic!("unexpected rpc reply: {other:?}"),
        }

        let status = send_rpc_endpoint(&endpoint, &XpcRpcRequest::Status, 2000).unwrap();
        match status {
            XpcRpcResponse::Status(st) => {
                assert_eq!(st.active_sessions, 2);
                assert_eq!(st.media_worker_pid, Some(4242));
            }
            other => panic!("unexpected status reply: {other:?}"),
        }

        let mut client = open_ipc_stream_endpoint(&endpoint, 2000).unwrap();
        client.set_nonblocking(false).unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        client.write_all(b"hello-xpc-no-tmp").unwrap();
        let mut reply = [0u8; 32];
        let n = client.read(&mut reply).unwrap();
        assert_eq!(&reply[..n], b"hello-xpc-no-tmp");
        assert_eq!(handler.streams.lock().unwrap().len(), 1);
        assert!(server.is_alive());
    }

    #[test]
    fn unregistered_mach_service_listener_reports_not_alive() {
        let handler = Arc::new(EchoHandler {
            streams: Mutex::new(Vec::new()),
        });
        // Checking in a MachService name not declared in our launchd plist causes
        // xpc_connection_create_mach_service to deliver XPC_ERROR_CONNECTION_INVALID
        // asynchronously, flipping `is_alive()` to false.
        if let Ok(server) = XpcMachServer::start_mach_service(
            "work.kapi.kapidesk.unregistered.test.listener",
            handler,
        ) {
            let deadline = std::time::Instant::now() + Duration::from_secs(2);
            while server.is_alive() && std::time::Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(20));
            }
            assert!(
                !server.is_alive(),
                "unregistered MachService listener must transition to not-alive"
            );
        }
    }

    #[test]
    fn missing_mach_service_returns_error_quickly() {
        let res = send_rpc(
            "work.kapi.kapidesk.nonexistent.test.service",
            false,
            &XpcRpcRequest::Ping,
            500,
        );
        assert!(res.is_err());
    }
}

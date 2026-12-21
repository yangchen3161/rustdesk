#![cfg(target_os = "macos")]

use std::{
    net::SocketAddr,
    os::unix::{
        io::{FromRawFd, IntoRawFd},
        net::UnixStream as StdUnixStream,
    },
    sync::Arc,
    time::Duration,
};

use bytes::Bytes;
use hbb_common::{
    bytes_codec::BytesCodec,
    futures::{SinkExt, StreamExt},
    tokio::{
        self,
        net::{TcpListener, TcpStream, UnixStream as TokioUnixStream},
        sync::mpsc,
    },
    tokio_util::codec::Framed,
    Stream,
};
use kapidesk_headless::{
    control_plane::{self, AgentXpcHandler},
    media_supervisor::{self, ConnectionMeta, MediaSupervisor},
};
use kapidesk_xpc::{
    open_ipc_stream_endpoint, send_rpc_endpoint, send_rpc_endpoint_with_fd, XpcMachServer,
    XpcRpcRequest, XpcRpcResponse,
};
use serde_json::{json, Value};

static SELF_PID_TEST_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
static ISOLATED_HOME_ONCE: std::sync::Once = std::sync::Once::new();

/// Redirects `$HOME` to a per-process temp directory before any `Config` static
/// initializes so running `cargo test --test phase2_e2e` never mutates the
/// developer's live `~/Library/Preferences/com.carriez.RustDesk/RustDesk2.toml`.
fn isolate_test_home() {
    ISOLATED_HOME_ONCE.call_once(|| {
        let dir = std::env::temp_dir().join(format!(
            "kapidesk-phase2-e2e-home-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(dir.join("Library/Preferences"));
        std::env::set_var("HOME", &dir);
    });
}

#[tokio::test]
async fn xpc_control_plane_serves_ipc_json_and_options_ack_without_touching_tmp() {
    isolate_test_home();
    let _guard = SELF_PID_TEST_LOCK.lock().await;
    let (tx, mut rx) = mpsc::unbounded_channel::<StdUnixStream>();
    let handler = Arc::new(AgentXpcHandler::new_for_test(tx));
    let server = XpcMachServer::start_anonymous(handler).unwrap();
    let endpoint = server.copy_endpoint().unwrap();

    tokio::spawn(async move {
        while let Some(std_s) = rx.recv().await {
            let ts = TokioUnixStream::from_std(std_s).unwrap();
            tokio::spawn(control_plane::serve_ipc_stream(ts));
        }
    });

    // 1. Verify XPC Status RPC works in-kernel.
    let resp = send_rpc_endpoint(&endpoint, &XpcRpcRequest::Status, 2000).unwrap();
    match resp {
        XpcRpcResponse::Status(st) => {
            assert_eq!(st.agent_pid, std::process::id());
            assert_eq!(st.app_name, "KapiDesk");
        }
        other => panic!("unexpected status reply: {other:?}"),
    }

    // 2. Verify XPC open_ipc passes an anonymous socketpair fd (zero /tmp paths!)
    //    and responds with OnlineStatus, HasNoActiveConns, and Options ACK.
    let std_client = open_ipc_stream_endpoint(&endpoint, 2000).unwrap();
    let tokio_client = TokioUnixStream::from_std(std_client).unwrap();
    let mut framed = Framed::new(tokio_client, BytesCodec::new());

    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "OnlineStatus", "c": null})).unwrap(),
        ))
        .await
        .unwrap();
    let reply_bytes = tokio::time::timeout(Duration::from_secs(2), framed.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let reply: Value = serde_json::from_slice(&reply_bytes).unwrap();
    assert_eq!(reply["t"], "OnlineStatus");
    assert!(reply["c"].is_array());

    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "HasNoActiveConns", "c": null})).unwrap(),
        ))
        .await
        .unwrap();
    let reply_bytes = tokio::time::timeout(Duration::from_secs(2), framed.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let reply: Value = serde_json::from_slice(&reply_bytes).unwrap();
    assert_eq!(reply["t"], "HasNoActiveConns");
    assert_eq!(reply["c"], true);

    // 3. Verify Options update returns mandatory {"t":"Options","c":null} ACK.
    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "Options", "c": null})).unwrap(),
        ))
        .await
        .unwrap();
    let opts_bytes = tokio::time::timeout(Duration::from_secs(2), framed.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let opts_val: Value = serde_json::from_slice(&opts_bytes).unwrap();
    assert_eq!(opts_val["t"], "Options");
    assert!(opts_val["c"].is_object());

    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "Options", "c": opts_val["c"]})).unwrap(),
        ))
        .await
        .unwrap();
    let ack_bytes = tokio::time::timeout(Duration::from_secs(2), framed.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let ack_val: Value = serde_json::from_slice(&ack_bytes).unwrap();
    assert_eq!(ack_val["t"], "Options");
    assert!(ack_val["c"].is_null());
}

#[tokio::test]
async fn daemon_sync_only_channel_rejects_non_sync_messages() {
    isolate_test_home();
    let (a, b) = TokioUnixStream::pair().unwrap();
    tokio::spawn(control_plane::serve_daemon_sync_only_ipc_stream(a));
    let mut framed = Framed::new(b, BytesCodec::new());
    // Send forbidden Close tag — daemon must close the connection immediately without exiting.
    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "Close", "c": null})).unwrap(),
        ))
        .await
        .unwrap();
    let next = tokio::time::timeout(Duration::from_secs(2), framed.next())
        .await
        .unwrap();
    assert!(next.is_none());
}

#[tokio::test]
async fn media_worker_xpc_fd_handoff_enforces_worker_pid_and_isolates_crash() {
    isolate_test_home();
    let _guard = SELF_PID_TEST_LOCK.lock().await;
    std::env::set_var(media_supervisor::ENV_MEDIA_WORKER_BIN, "/usr/bin/true");
    let sup = MediaSupervisor::global();

    let (tx, _rx) = mpsc::unbounded_channel::<StdUnixStream>();
    let handler = Arc::new(AgentXpcHandler::new_for_test(tx));
    let server = XpcMachServer::start_anonymous(handler).unwrap();
    let endpoint = Arc::new(server.copy_endpoint().unwrap());

    // 1. Before authorizing self PID as the spawned worker, WorkerPullSession MUST be rejected!
    sup.set_allow_self_pid_for_test(false);
    let rejected = send_rpc_endpoint_with_fd(
        &endpoint,
        &XpcRpcRequest::WorkerPullSession {
            worker_pid: 99999,
            wait_ms: 100,
            last_config_gen: 0,
        },
        1000,
    );
    assert!(rejected.is_err(), "non-worker caller must be rejected from WorkerPullSession");

    // 2. Authorize test process as the worker and verify full XPC fd handoff + crash isolation.
    sup.set_allow_self_pid_for_test(true);

    let remote_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let remote_port = remote_listener.local_addr().unwrap().port();
    let remote_client_task = tokio::spawn(async move {
        let tcp = TcpStream::connect(("127.0.0.1", remote_port))
            .await
            .unwrap();
        let local = tcp.local_addr().unwrap();
        let mut s = Stream::from(tcp, local);
        s.send_bytes(Bytes::from_static(b"hello-from-controller"))
            .await
            .unwrap();
        let echoed = tokio::time::timeout(Duration::from_secs(5), s.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(&echoed[..], b"hello-from-media-worker");
        let eof = tokio::time::timeout(Duration::from_secs(5), s.next())
            .await
            .unwrap();
        assert!(eof.is_none() || eof.unwrap().is_err());
    });

    let (remote_accepted, peer_addr) = remote_listener.accept().await.unwrap();
    let remote_local = remote_accepted.local_addr().unwrap();
    let remote_stream = Stream::from(remote_accepted, remote_local);

    let srv_ptr = media_supervisor::new();
    let bridge_task = tokio::spawn(async move {
        media_supervisor::create_tcp_connection(
            srv_ptr,
            remote_stream,
            peer_addr,
            true,
            ConnectionMeta::default(),
        )
        .await
    });

    let ep_clone = endpoint.clone();
    let initial_config_gen = sup.config_gen();
    let (pull_resp, transferred_fd) = tokio::task::spawn_blocking(move || {
        send_rpc_endpoint_with_fd(
            &ep_clone,
            &XpcRpcRequest::WorkerPullSession {
                worker_pid: std::process::id(),
                wait_ms: 2000,
                last_config_gen: initial_config_gen,
            },
            4000,
        )
    })
    .await
    .unwrap()
    .unwrap();

    let desc = match pull_resp {
        XpcRpcResponse::SessionHandoff(Some(d)) => d,
        other => panic!("expected session handoff descriptor, got {other:?}"),
    };
    assert!(desc.temporary_password.as_deref().is_some_and(|p| !p.is_empty()));
    assert!(desc.sync_config_json.as_deref().is_some_and(|j| !j.is_empty()));

    let owned_fd = transferred_fd.expect("expected pre-connected loopback TCP fd transferred over XPC");
    let std_tcp = unsafe { std::net::TcpStream::from_raw_fd(owned_fd.into_raw_fd()) };
    let worker_tcp = TcpStream::from_std(std_tcp).unwrap();
    let worker_local: SocketAddr = worker_tcp.local_addr().unwrap();
    let mut worker_stream = Stream::from(worker_tcp, worker_local);

    let msg = tokio::time::timeout(Duration::from_secs(5), worker_stream.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(&msg[..], b"hello-from-controller");
    worker_stream
        .send_bytes(Bytes::from_static(b"hello-from-media-worker"))
        .await
        .unwrap();

    // Simulate abrupt worker crash — agent must survive cleanly.
    drop(worker_stream);

    remote_client_task.await.unwrap();
    bridge_task.await.unwrap().unwrap();
    sup.set_allow_self_pid_for_test(false);

    assert_eq!(MediaSupervisor::global().active_sessions(), 0);
    let pong = send_rpc_endpoint(&endpoint, &XpcRpcRequest::Ping, 2000).unwrap();
    match pong {
        XpcRpcResponse::Pong { agent_pid } => assert_eq!(agent_pid, std::process::id()),
        other => panic!("expected Pong after worker crash, got {other:?}"),
    }
}

#[tokio::test]
async fn worker_runtime_state_temp_password_config_reload_and_switch_sides_sync() {
    isolate_test_home();
    let _guard = SELF_PID_TEST_LOCK.lock().await;
    use hbb_common::bytes_codec::BytesCodec;
    use hbb_common::futures::{SinkExt, StreamExt};
    use hbb_common::tokio_util::codec::Framed;
    use serde_json::{json, Value};

    let sup = MediaSupervisor::global();
    sup.set_allow_self_pid_for_test(true);

    let (tx, mut rx) = mpsc::unbounded_channel::<StdUnixStream>();
    let handler = Arc::new(AgentXpcHandler::new_for_test(tx));
    let server = XpcMachServer::start_anonymous(handler).unwrap();
    let endpoint = Arc::new(server.copy_endpoint().unwrap());

    let ipc_task = tokio::spawn(async move {
        while let Some(std_s) = rx.recv().await {
            if let Ok(ts) = tokio::net::UnixStream::from_std(std_s) {
                tokio::spawn(control_plane::serve_ipc_stream(ts));
            }
        }
    });

    // 1. Worker rotates temporary password -> agent IPC immediately reports rotated password
    // and returns a monotonic temp_password_gen.
    let ack = send_rpc_endpoint(
        &endpoint,
        &XpcRpcRequest::WorkerTempPasswordRotated {
            worker_pid: std::process::id(),
            new_password: "rotated-one-time-pw-99".to_owned(),
        },
        2000,
    )
    .unwrap();
    let rotated_gen = match ack {
        XpcRpcResponse::TempPasswordSynced { temp_password_gen } => temp_password_gen,
        other => panic!("expected TempPasswordSynced, got {other:?}"),
    };
    assert!(rotated_gen >= 2);

    // 2. Worker reports live MouseMoveTime, ClickTime, ControlPermissionsRemoteModify, VideoConnCount.
    let state_ack = send_rpc_endpoint(
        &endpoint,
        &XpcRpcRequest::WorkerRuntimeState {
            worker_pid: std::process::id(),
            mouse_move_time: 123_456_789,
            click_time: 987_654_321,
            remote_modify_perm: Some(false),
            remote_video_sessions: 2,
        },
        2000,
    )
    .unwrap();
    assert!(matches!(state_ack, XpcRpcResponse::Ack { ok: true, .. }));

    let ep_ipc = endpoint.clone();
    let std_client = tokio::task::spawn_blocking(move || {
        kapidesk_xpc::open_ipc_stream_endpoint(&ep_ipc, 2000).unwrap()
    })
    .await
    .unwrap();
    let mut framed = Framed::new(
        tokio::net::UnixStream::from_std(std_client).unwrap(),
        BytesCodec::new(),
    );

    // Verify temporary password synced to agent
    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "Config", "c": ["temporary-password", null]})).unwrap(),
        ))
        .await
        .unwrap();
    let pw_reply: Value = serde_json::from_slice(&framed.next().await.unwrap().unwrap()).unwrap();
    assert_eq!(pw_reply["c"][1], json!("rotated-one-time-pw-99"));

    // Verify MouseMoveTime, ClickTime, ControlPermissionsRemoteModify, VideoConnCount
    for (req, expected_c) in [
        (json!({"t": "MouseMoveTime", "c": 0}), json!(123_456_789)),
        (json!({"t": "ClickTime", "c": 0}), json!(987_654_321)),
        (json!({"t": "ControlPermissionsRemoteModify", "c": null}), json!(false)),
        (json!({"t": "VideoConnCount", "c": null}), json!(2)),
    ] {
        framed
            .send(Bytes::from(serde_json::to_vec(&req).unwrap()))
            .await
            .unwrap();
        let rep: Value = serde_json::from_slice(&framed.next().await.unwrap().unwrap()).unwrap();
        assert_eq!(rep["c"], expected_c, "mismatch for {req}");
    }

    // 3a. Direction 1 SwitchSides: Mac A GUI calls SwitchSidesRequest -> Mac A worker claims once
    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "SwitchSidesRequest", "c": "peer-42"})).unwrap(),
        ))
        .await
        .unwrap();
    let ss_rep: Value = serde_json::from_slice(&framed.next().await.unwrap().unwrap()).unwrap();
    let ss_uuid = ss_rep["c"].as_str().unwrap().to_owned();
    assert!(!ss_uuid.is_empty());

    let claim_ok = send_rpc_endpoint(
        &endpoint,
        &XpcRpcRequest::WorkerClaimOutboundSwitchSides {
            worker_pid: std::process::id(),
            id: "peer-42".to_owned(),
            uuid: ss_uuid.clone(),
        },
        2000,
    )
    .unwrap();
    assert!(matches!(claim_ok, XpcRpcResponse::BoolResult { allowed: true }));

    let claim_replay = send_rpc_endpoint(
        &endpoint,
        &XpcRpcRequest::WorkerClaimOutboundSwitchSides {
            worker_pid: std::process::id(),
            id: "peer-42".to_owned(),
            uuid: ss_uuid,
        },
        2000,
    )
    .unwrap();
    assert!(matches!(
        claim_replay,
        XpcRpcResponse::BoolResult { allowed: false }
    ));

    // 3b. Direction 2 SwitchSides: Mac B worker inserts pending UUID -> Mac B GUI checks & consumes once
    let pending_uuid = uuid::Uuid::new_v4().to_string();
    let ins_ok = send_rpc_endpoint(
        &endpoint,
        &XpcRpcRequest::WorkerInsertPendingSwitchSides {
            worker_pid: std::process::id(),
            id: "peer-99".to_owned(),
            uuid: pending_uuid.clone(),
        },
        2000,
    )
    .unwrap();
    assert!(matches!(ins_ok, XpcRpcResponse::BoolResult { allowed: true }));
    // Duplicate insert of the same UUID within 10s TTL must be rejected.
    let ins_dup = send_rpc_endpoint(
        &endpoint,
        &XpcRpcRequest::WorkerInsertPendingSwitchSides {
            worker_pid: std::process::id(),
            id: "peer-99".to_owned(),
            uuid: pending_uuid.clone(),
        },
        2000,
    )
    .unwrap();
    assert!(matches!(ins_dup, XpcRpcResponse::BoolResult { allowed: false }));

    for (action, expected) in [("Check", true), ("Consume", true), ("Consume", false)] {
        framed
            .send(Bytes::from(
                serde_json::to_vec(&json!({
                    "t": "SwitchSidesUuid",
                    "c": [pending_uuid, "peer-99", action, null]
                }))
                .unwrap(),
            ))
            .await
            .unwrap();
        let rep: Value = serde_json::from_slice(&framed.next().await.unwrap().unwrap()).unwrap();
        assert_eq!(rep["c"][3], json!(expected), "SwitchSidesUuid {action}");
    }

    // 4. Setting & clearing voice-call-input bumps config_gen -> WorkerPullSession wakes with full ConfigReload
    let gen_before = sup.config_gen();
    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "Config", "c": ["voice-call-input", "MacBook Mic"]}))
                .unwrap(),
        ))
        .await
        .unwrap();
    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "Config", "c": ["voice-call-input", null]})).unwrap(),
        ))
        .await
        .unwrap();
    let mic_rep: Value = serde_json::from_slice(&framed.next().await.unwrap().unwrap()).unwrap();
    assert_eq!(mic_rep["c"][1], json!("MacBook Mic"));

    let ep_reload = endpoint.clone();
    let (reload_resp, _) = tokio::task::spawn_blocking(move || {
        send_rpc_endpoint_with_fd(
            &ep_reload,
            &XpcRpcRequest::WorkerPullSession {
                worker_pid: std::process::id(),
                wait_ms: 500,
                last_config_gen: gen_before,
            },
            2000,
        )
        .unwrap()
    })
    .await
    .unwrap();
    let gen_after = match reload_resp {
        XpcRpcResponse::ConfigReload(cfg) => {
            assert!(cfg.config_gen > gen_before);
            assert_eq!(cfg.voice_call_input, "MacBook Mic");
            assert!(cfg.sync_config_json.as_deref().is_some_and(|s| !s.is_empty()));
            assert!(cfg.temp_password_gen >= rotated_gen);
            cfg.config_gen
        }
        other => panic!("expected ConfigReload, got {other:?}"),
    };

    // Clearing voice-call-input to "" must explicitly deliver empty string in ConfigReload.
    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "Config", "c": ["voice-call-input", ""]})).unwrap(),
        ))
        .await
        .unwrap();
    framed
        .send(Bytes::from(
            serde_json::to_vec(&json!({"t": "Config", "c": ["voice-call-input", null]})).unwrap(),
        ))
        .await
        .unwrap();
    let _ = framed.next().await.unwrap().unwrap();
    let ep_clear = endpoint.clone();
    let (clear_resp, _) = tokio::task::spawn_blocking(move || {
        send_rpc_endpoint_with_fd(
            &ep_clear,
            &XpcRpcRequest::WorkerPullSession {
                worker_pid: std::process::id(),
                wait_ms: 500,
                last_config_gen: gen_after,
            },
            2000,
        )
        .unwrap()
    })
    .await
    .unwrap();
    match clear_resp {
        XpcRpcResponse::ConfigReload(cfg) => {
            assert_eq!(cfg.voice_call_input, "");
        }
        other => panic!("expected ConfigReload for cleared mic, got {other:?}"),
    }

    sup.set_allow_self_pid_for_test(false);
    ipc_task.abort();
}

#[test]
fn priority_elevation_and_fast_path_pid_matching_work_on_macos() {
    kapidesk_headless::power::elevate_process_priority();
    kapidesk_headless::power::elevate_current_thread_qos();

    let cur_exe = std::env::current_exe().unwrap();
    let uid = unsafe { libc::geteuid() };
    let pid = std::process::id();

    assert!(kapidesk_headless::power::pid_matches_exact_path(pid, uid, &cur_exe));
    assert!(!kapidesk_headless::power::pid_matches_exact_path(pid, uid.saturating_add(1), &cur_exe));
    assert!(!kapidesk_headless::power::pid_matches_exact_path(1, uid, &cur_exe));
    assert_eq!(
        kapidesk_headless::power::find_user_proc_by_exact_path(uid, &cur_exe),
        Some(pid)
    );
    assert!(kapidesk_headless::power::count_user_procs_by_exact_path(uid, &cur_exe) >= 1);
}

#[test]
fn xpc_agent_heartbeat_rpc_roundtrips_cleanly() {
    use kapidesk_xpc::{PeerCredentials, XpcRpcReply, XpcServerHandler};
    use std::sync::atomic::{AtomicU64, Ordering};

    struct HbServer {
        last_seq: AtomicU64,
    }

    impl XpcServerHandler for HbServer {
        fn on_open_ipc(&self, _peer: PeerCredentials, _s: StdUnixStream) -> bool {
            false
        }

        fn on_rpc(&self, peer: PeerCredentials, req: XpcRpcRequest) -> Result<XpcRpcReply, String> {
            match req {
                XpcRpcRequest::AgentHeartbeat {
                    agent_pid,
                    event_loop_seq,
                    ..
                } => {
                    assert_eq!(peer.pid as u32, agent_pid);
                    self.last_seq.store(event_loop_seq, Ordering::SeqCst);
                    Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                        ok: true,
                        message: "hb ok".to_owned(),
                    }))
                }
                _ => Err("unexpected".to_owned()),
            }
        }
    }

    let handler = Arc::new(HbServer {
        last_seq: AtomicU64::new(0),
    });
    let server = XpcMachServer::start_anonymous(handler.clone()).unwrap();
    let endpoint = server.copy_endpoint().unwrap();

    let resp = send_rpc_endpoint(
        &endpoint,
        &XpcRpcRequest::AgentHeartbeat {
            agent_pid: std::process::id(),
            console_uid: unsafe { libc::geteuid() },
            event_loop_seq: 42,
            online_state: 1,
            active_sessions: 0,
            stop_service: false,
        },
        2000,
    )
    .unwrap();
    assert!(matches!(resp, XpcRpcResponse::Ack { ok: true, .. }));
    assert_eq!(handler.last_seq.load(Ordering::SeqCst), 42);
}

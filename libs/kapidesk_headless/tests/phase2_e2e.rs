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

#[tokio::test]
async fn xpc_control_plane_serves_ipc_json_and_options_ack_without_touching_tmp() {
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
    let (pull_resp, transferred_fd) = tokio::task::spawn_blocking(move || {
        send_rpc_endpoint_with_fd(
            &ep_clone,
            &XpcRpcRequest::WorkerPullSession {
                worker_pid: std::process::id(),
                wait_ms: 2000,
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

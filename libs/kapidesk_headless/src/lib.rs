//! Pure-headless macOS background agent & root daemon library.
//!
//! Zero AppKit, Cocoa, Foundation, Flutter, ScreenCaptureKit, or VideoToolbox
//! linkage — reuses the exact `src/rendezvous_mediator.rs` and
//! `src/kcp_stream.rs` state machines while delegating active remote media
//! sessions to the on-demand `RustDesk --media-worker` child process.

pub mod common_shim;
pub mod control_plane;
pub mod disk_log;
pub mod hbbs_sync;
pub mod media_supervisor;
pub mod plists;
pub mod power;
pub mod trusted_devices_store;

pub use common_shim as common;
pub use common_shim::*;
pub use media_supervisor as server;
pub(crate) use media_supervisor::accept_connection;
pub use media_supervisor::{connect_relay_stream, create_relay_connection, create_tcp_connection};

pub mod platform {
    pub fn is_installed() -> bool {
        true
    }

    pub fn installing_service() -> bool {
        false
    }
}

pub mod hbbs_http {
    pub mod sync {
        pub fn start() {
            crate::hbbs_sync::start();
        }
    }
}

pub mod lan {
    pub fn start_listening() -> hbb_common::ResultType<()> {
        Ok(())
    }
}

/// Minimal compile-time stub so `src/rendezvous_mediator.rs` compiles without
/// pulling in `libs/scrap` (VideoToolbox / ScreenCaptureKit / AVFoundation).
pub mod scrap {
    pub mod codec {
        pub fn test_av1() {}
    }
}

#[path = "../../../src/kcp_stream.rs"]
pub mod kcp_stream;

#[path = "../../../src/rendezvous_mediator.rs"]
pub mod rendezvous_mediator;

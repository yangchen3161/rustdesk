use librustdesk::*;

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
fn main() {
    let args: Vec<String> = std::env::args().collect();
    crate::common::load_custom_client();
    if args.len() > 1 && args[1] == "--write-plists" {
        if let Err(e) = librustdesk::platform::write_plists() {
            eprintln!("Failed to write plists: {}", e);
            std::process::exit(1);
        }
        std::process::exit(0);
    }
    // Bounded, non-blocking, ENOSPC-shedding logger so disk exhaustion never
    // blocks the root watchdog or grows RSS via an unbounded async queue.
    librustdesk::kapi_disk_log::init_bounded_disk_log("service");
    librustdesk::platform::macos::cleanup_stale_config_temp_files_default();
    crate::start_os_service();
}

fn main() {
    println!("cargo:rerun-if-env-changed=CARGO_CFG_TARGET_OS");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        println!("cargo:rerun-if-changed=src/macos_headless_sys.c");
        cc::Build::new()
            .file("src/macos_headless_sys.c")
            .flag("-Wall")
            .flag("-Wextra")
            .flag("-Wno-unused-parameter")
            .compile("kapidesk_headless_sys");
        // Strictly minimal headless frameworks ONLY — NO AppKit, NO Cocoa,
        // NO Foundation, NO Flutter, NO VideoToolbox, NO ScreenCaptureKit!
        println!("cargo:rustc-link-lib=framework=IOKit");
        println!("cargo:rustc-link-lib=framework=CoreFoundation");
        println!("cargo:rustc-link-lib=framework=SystemConfiguration");
    }
}

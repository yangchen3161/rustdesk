fn main() {
    #[cfg(target_os = "macos")]
    {
        println!("cargo:rerun-if-changed=src/macos_xpc.c");
        cc::Build::new()
            .file("src/macos_xpc.c")
            .flag("-Wall")
            .flag("-Wextra")
            .flag("-Wno-unused-parameter")
            .compile("kapidesk_xpc_native");
    }
}

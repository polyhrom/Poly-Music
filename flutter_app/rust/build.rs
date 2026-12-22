// Stamps the flutter_rust_bridge content hash into the library as plain text, so the
// release script can check the APK carries a Rust build that matches the Dart side
// (a stale libpoly_core.so in 1.3.3 hung the app on the splash screen).
fn main() {
    println!("cargo:rerun-if-changed=src/frb_generated.rs");
    let src = std::fs::read_to_string("src/frb_generated.rs").unwrap_or_default();
    let hash = src
        .lines()
        .find(|l| l.contains("FLUTTER_RUST_BRIDGE_CODEGEN_CONTENT_HASH: i32 ="))
        .and_then(|l| l.split('=').nth(1))
        .map(|v| v.trim().trim_end_matches(';').to_string())
        .unwrap_or_default();
    println!("cargo:rustc-env=POLY_FRB_HASH={hash}");
}

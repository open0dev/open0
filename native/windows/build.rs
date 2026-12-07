// SPDX-License-Identifier: Apache-2.0
// Embeds the app manifest (per-monitor DPI, visual styles, asInvoker) with the linker,
// so no resource compiler is needed.
fn main() {
    println!("cargo:rerun-if-changed=open0.manifest");
    let target = std::env::var("TARGET").unwrap_or_default();
    if target.contains("windows-msvc") {
        let manifest = std::path::Path::new(&std::env::var("CARGO_MANIFEST_DIR").unwrap()).join("open0.manifest");
        println!("cargo:rustc-link-arg-bins=/MANIFEST:EMBED");
        println!("cargo:rustc-link-arg-bins=/MANIFESTINPUT:{}", manifest.display());
    }
}

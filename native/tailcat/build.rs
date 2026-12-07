// SPDX-License-Identifier: Apache-2.0
// Test binaries that load libtailcat.dll need a Windows compatibility manifest (see tests.manifest).
fn main() {
    println!("cargo:rerun-if-changed=../tests.manifest");
    if std::env::var("TARGET").unwrap_or_default().contains("windows-msvc") {
        let manifest = std::path::Path::new(&std::env::var("CARGO_MANIFEST_DIR").unwrap()).join("../tests.manifest");
        println!("cargo:rustc-link-arg-tests=/MANIFEST:EMBED");
        println!("cargo:rustc-link-arg-tests=/MANIFESTINPUT:{}", manifest.display());
    }
}

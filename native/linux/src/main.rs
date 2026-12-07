// SPDX-License-Identifier: Apache-2.0
//! `open0`: Open0 for Linux. A terminal for the Open0 apps on iPhone, iPad and Mac, over
//! Tailcat, as the user who runs it. See docs/LINUX.md.
//!
//! It also runs on macOS, for trying it from the apps during development.

#[cfg(unix)]
mod qr;
#[cfg(unix)]
mod serve;
#[cfg(any(unix, test))]
mod system;
#[cfg(any(unix, test))]
mod vault;

#[cfg(not(unix))]
fn main() {
    eprintln!("open0 (Open0 for Linux) only runs on Linux.");
    std::process::exit(1);
}

#[cfg(unix)]
fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let code = match args.first().map(String::as_str) {
        Some("serve") => serve::run(&args[1..]),
        Some("--version" | "version") => {
            println!("open0 {}", env!("CARGO_PKG_VERSION"));
            0
        }
        Some("info") => {
            let d = system::this_device();
            println!("name: {}", system::host_name());
            println!("kind: {}", d.kind);
            println!("model: {}", d.model.unwrap_or_default());
            println!("os: {}", d.os.unwrap_or_default());
            0
        }
        None | Some("help" | "--help" | "-h") => {
            println!("open0 {}: Open0 for Linux (early)\n", env!("CARGO_PKG_VERSION"));
            println!("  open0 serve [--pair]   run in the foreground; --pair adds a device (QR code and link)");
            println!("  open0 info             what this computer tells a device");
            println!("  open0 version          the version\n");
            println!("serve options: --config DIR, --tailcat-lib PATH, --allow-root, --yes (allow the first device");
            println!("without asking: for scripted tests only)");
            0
        }
        Some(other) => {
            eprintln!("open0: unknown command {other:?}. Try open0 help.");
            2
        }
    };
    std::process::exit(code);
}

// SPDX-License-Identifier: Apache-2.0
//! `open0d`: the Open0 for Linux service. systemd starts it (see `open0 install-service`); the
//! `open0` CLI talks to it.

#[cfg(not(unix))]
fn main() {
    eprintln!("open0d (Open0 for Linux) only runs on Linux.");
    std::process::exit(1);
}

#[cfg(unix)]
fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if matches!(args.first().map(String::as_str), Some("--help" | "-h")) {
        println!("open0d [--config DIR] [--tailcat-lib PATH] [--allow-root]: the Open0 service. See open0 --help.");
        return;
    }
    std::process::exit(open0_linux::daemon::run(&args, false));
}

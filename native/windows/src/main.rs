// SPDX-License-Identifier: Apache-2.0
//! Open0 for Windows: a small host that the Open0 apps on Mac, iPhone and iPad connect to.
//! See `docs/WINDOWS.md`.

#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
mod app;
#[cfg(windows)]
mod capture;
#[cfg(windows)]
mod desktop;
#[cfg(windows)]
mod encoder;
#[cfg(windows)]
mod log;
#[cfg(windows)]
mod startup;
#[cfg(windows)]
mod tray;
#[cfg(windows)]
mod vault;
#[cfg(windows)]
mod video;
#[cfg(windows)]
mod wide;

#[cfg(windows)]
fn main() {
    app::run();
}

#[cfg(not(windows))]
fn main() {
    eprintln!("open0-helper runs on Windows. The engine and protocol crates build and test anywhere.");
    std::process::exit(1);
}

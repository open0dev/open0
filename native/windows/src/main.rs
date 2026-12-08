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
mod ui;
#[cfg(windows)]
mod update;
#[cfg(windows)]
mod vault;
#[cfg(windows)]
mod video;
#[cfg(windows)]
mod wide;

#[cfg(windows)]
fn main() {
    // `--render-screens <dir>` draws every screen with sample data to PNG files (used in CI).
    let args: Vec<String> = std::env::args().collect();
    if let Some(i) = args.iter().position(|a| a == "--render-screens") {
        let dir = args.get(i + 1).map(std::path::PathBuf::from).unwrap_or_else(|| "screens".into());
        if let Err(e) = ui::render_samples(&dir) {
            eprintln!("render failed: {e}");
            std::process::exit(1);
        }
        return;
    }
    app::run();
}

#[cfg(not(windows))]
fn main() {
    eprintln!("open0-helper runs on Windows. The engine and protocol crates build and test anywhere.");
    std::process::exit(1);
}

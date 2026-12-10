// SPDX-License-Identifier: Apache-2.0
//! Open0 for Linux: a terminal and the screen for the Open0 apps on iPhone, iPad and Mac, over
//! Tailcat, as the user who runs it. `open0d` is the service; `open0` is the CLI that talks to it over a Unix
//! socket, and `open0 serve` runs the service in the foreground. See docs/LINUX.md.
//!
//! It also runs on macOS, for trying it from the apps during development.

#[cfg(unix)]
pub mod cli;
#[cfg(unix)]
pub mod control;
#[cfg(unix)]
pub mod daemon;
#[cfg(target_os = "linux")]
pub mod desktop;
#[cfg(any(unix, test))]
pub mod policy;
#[cfg(unix)]
mod qr;
#[cfg(unix)]
pub mod screen;
#[cfg(unix)]
pub mod service;
#[cfg(any(unix, test))]
pub mod system;
#[cfg(unix)]
pub mod units;
#[cfg(any(unix, test))]
pub mod vault;

/// The name of the account this runs as.
#[cfg(unix)]
pub fn current_user() -> String {
    open0_pty::Account::current().map(|a| a.name).unwrap_or_else(|_| "?".into())
}

// SPDX-License-Identifier: Apache-2.0
//! Shells for terminal sessions, as the Mac's `TerminalShell` runs them:
//!
//! - [`Pty`] spawns one program on a new pseudo-terminal, in its own session with the PTY as
//!   its controlling terminal, with a clean environment, default signals and no inherited fds.
//! - [`Shells`] implements the engine's `Terminals`: one shell per key, output kept for
//!   re-attach, limits, and ending shells when their device goes.
//!
//! Unix only.
#![cfg(unix)]

mod pty;
mod shells;

pub use pty::{Account, Pty, ShellCommand};
pub use shells::{Limits, Shells};

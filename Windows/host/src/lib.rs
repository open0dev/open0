// SPDX-License-Identifier: Apache-2.0
//! The Windows helper's host engine, without any Windows code: pairing, Get Help, trusted
//! devices and screen sessions over Tailcat. The app plugs in the screen, input and the
//! sealed store; tests plug in fakes and an in-memory network.

pub mod engine;
pub mod net;
pub mod store;

#[cfg(test)]
mod fake;
#[cfg(test)]
mod tests;

pub use engine::{Access, Desktop, Event, Host, NoVideo, PairingPrompt, Snapshot, Timing, Video, VideoOut};

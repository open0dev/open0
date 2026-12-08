// SPDX-License-Identifier: Apache-2.0
//! The host engine shared by the Windows and Linux apps, with no platform code: pairing, Get
//! Help, trusted devices, and screen and terminal sessions over Tailcat. The app plugs in what
//! it offers (screen and input, terminals) and the sealed store; tests plug in fakes and an
//! in-memory network.

pub mod engine;
pub mod h264;
pub mod net;
pub mod pixels;
pub mod store;

#[cfg(test)]
mod fake;
#[cfg(test)]
mod tests;

pub use engine::{
    Access, Desktop, Event, Features, Host, NoVideo, Out, PairingPrompt, Snapshot, Terminal, Terminals, Timing, Video,
    VideoOut,
};

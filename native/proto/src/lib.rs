// SPDX-License-Identifier: Apache-2.0
//! Open0 wire protocol v1, as in `docs/PROTOCOL.md`. A port of the parts of
//! `Sources/PortholeCore` a host needs: framing (`Wire.swift`), control messages
//! (`Messages.swift`), video payloads (`Video.swift`), pairing links, the pairing code,
//! session HMAC and `HostProof` (`Pairing.swift`), and HID usages (`KeyMap.swift`).
//!
//! Platform-free, so its tests run anywhere.

pub mod b64;
pub mod crypto;
pub mod keymap;
pub mod messages;
pub mod pairing;
pub mod unlock;
pub mod video;
pub mod wire;

pub use messages::*;
pub use wire::{Frame, FrameDecoder, MessageType, WireError};

/// `portholeProtocolVersion`.
pub const PROTOCOL_VERSION: i64 = 1;
/// The port a host listens on, on its Tailcat address.
pub const DEFAULT_PORT: u16 = 7300;

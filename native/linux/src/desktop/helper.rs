// SPDX-License-Identifier: Apache-2.0
//! What `open0d` and `open0-wayland` (the Wayland screen helper) say to each other over the
//! helper's stdin and stdout. The helper is a separate program because it links PipeWire, which
//! servers without a desktop don't have; `open0d` starts one per screen session.
//!
//! - stdout, helper → service: frames of `kind u8 · length u32 (big endian) · payload`. `kind` is
//!   `MessageType::VideoFormat` or `VideoFrame` (passed on to the session as they are), or one of
//!   the `HELPER_*` kinds below.
//! - stdin, service → helper: one JSON `Command` per line.

use open0_proto::{InputEvent, QualityLevel};
use serde::{Deserialize, Serialize};
use std::io::{self, Read, Write};

/// A line for the service's log (UTF-8).
pub const HELPER_LOG: u8 = 0xF1;
/// The screen is shared: JSON `Ready`.
pub const HELPER_READY: u8 = 0xF2;
/// The screen can't be shared (UTF-8 reason); the helper exits after it.
pub const HELPER_FAILED: u8 = 0xF3;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Ready {
    pub width: u32,
    pub height: u32,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Command {
    Input { event: InputEvent, command_as_control: bool },
    Keyframe,
    Quality { level: QualityLevel },
    Pointer { shown: bool },
}

pub fn write_frame(w: &mut impl Write, kind: u8, payload: &[u8]) -> io::Result<()> {
    let mut head = [0u8; 5];
    head[0] = kind;
    head[1..].copy_from_slice(&(payload.len() as u32).to_be_bytes());
    w.write_all(&head)?;
    w.write_all(payload)?;
    w.flush()
}

/// Frames are capped well above the largest keyframe.
const MAX: usize = 32 << 20;

pub fn read_frame(r: &mut impl Read) -> io::Result<Option<(u8, Vec<u8>)>> {
    let mut head = [0u8; 5];
    match r.read_exact(&mut head) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let len = u32::from_be_bytes([head[1], head[2], head[3], head[4]]) as usize;
    if len > MAX {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "helper frame too large"));
    }
    let mut payload = vec![0; len];
    r.read_exact(&mut payload)?;
    Ok(Some((head[0], payload)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_and_commands_round_trip() {
        let mut buf = Vec::new();
        write_frame(&mut buf, HELPER_LOG, b"hello").unwrap();
        write_frame(&mut buf, HELPER_READY, b"{}").unwrap();
        let mut r = &buf[..];
        assert_eq!(read_frame(&mut r).unwrap(), Some((HELPER_LOG, b"hello".to_vec())));
        assert_eq!(read_frame(&mut r).unwrap(), Some((HELPER_READY, b"{}".to_vec())));
        assert_eq!(read_frame(&mut r).unwrap(), None);

        let c = Command::Input { event: InputEvent::PointerMove { x: 0.5, y: 0.5 }, command_as_control: true };
        let line = serde_json::to_string(&c).unwrap();
        assert_eq!(serde_json::from_str::<Command>(&line).unwrap(), c);
        let p = Command::Pointer { shown: false };
        assert_eq!(serde_json::from_str::<Command>(&serde_json::to_string(&p).unwrap()).unwrap(), p);
        let q = serde_json::to_string(&Command::Quality { level: QualityLevel::Low }).unwrap();
        assert!(matches!(serde_json::from_str::<Command>(&q).unwrap(), Command::Quality { level: QualityLevel::Low }));
    }
}

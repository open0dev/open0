// SPDX-License-Identifier: Apache-2.0
//! Framing: `length u32 BE (type + payload) | type u8 | payload`. Unknown types are skipped.

use serde::{de::DeserializeOwned, Serialize};
use std::fmt;

/// Message types this host knows. Others are skipped by the decoder.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum MessageType {
    Hello = 1,
    Challenge = 2,
    Auth = 3,
    AuthOk = 4,
    PairRequest = 5,
    PairResponse = 6,
    Refused = 7,
    Ping = 16,
    Pong = 17,
    VideoFormat = 32,
    VideoFrame = 33,
    RequestKeyframe = 34,
    Quality = 35,
    VideoLayout = 36,
    TextFocus = 37,
    LockState = 38,
    UnlockReady = 39,
    UnlockResult = 40,
    AudioFormat = 41,
    AudioPacket = 42,
    Displays = 43,
    Input = 48,
    PushGrant = 49,
    UnlockKey = 50,
    Unlock = 51,
    ClipboardRequest = 52,
    Audio = 53,
    SelectDisplay = 54,
    Pointer = 55,
    TerminalData = 64,
    TerminalResize = 65,
    TerminalReplay = 66,
    TerminalExit = 67,
    Clipboard = 72,
    FileOffer = 73,
    FileAnswer = 74,
    FileData = 75,
    FileAck = 76,
}

impl MessageType {
    pub fn from_u8(v: u8) -> Option<Self> {
        use MessageType::*;
        Some(match v {
            1 => Hello,
            2 => Challenge,
            3 => Auth,
            4 => AuthOk,
            5 => PairRequest,
            6 => PairResponse,
            7 => Refused,
            16 => Ping,
            17 => Pong,
            32 => VideoFormat,
            33 => VideoFrame,
            34 => RequestKeyframe,
            35 => Quality,
            36 => VideoLayout,
            37 => TextFocus,
            38 => LockState,
            39 => UnlockReady,
            40 => UnlockResult,
            41 => AudioFormat,
            42 => AudioPacket,
            43 => Displays,
            48 => Input,
            49 => PushGrant,
            50 => UnlockKey,
            51 => Unlock,
            52 => ClipboardRequest,
            53 => Audio,
            54 => SelectDisplay,
            55 => Pointer,
            64 => TerminalData,
            65 => TerminalResize,
            66 => TerminalReplay,
            67 => TerminalExit,
            72 => Clipboard,
            73 => FileOffer,
            74 => FileAnswer,
            75 => FileData,
            76 => FileAck,
            _ => return None,
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Frame {
    pub kind: MessageType,
    pub payload: Vec<u8>,
}

impl Frame {
    pub fn json<T: DeserializeOwned>(&self) -> Result<T, WireError> {
        serde_json::from_slice(&self.payload).map_err(|e| WireError::Unexpected(format!("{:?}: {e}", self.kind)))
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum WireError {
    FrameTooLarge(usize),
    EmptyFrame,
    Closed,
    Unexpected(String),
}

impl fmt::Display for WireError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            WireError::FrameTooLarge(n) => write!(f, "frame too large ({n} bytes)"),
            WireError::EmptyFrame => write!(f, "empty frame"),
            WireError::Closed => write!(f, "connection closed"),
            WireError::Unexpected(s) => write!(f, "unexpected: {s}"),
        }
    }
}

impl std::error::Error for WireError {}

/// Upper bound for one frame.
pub const MAX_FRAME: usize = 16 * 1024 * 1024;
/// For peers that haven't proved who they are.
pub const MAX_UNKNOWN_PEER_FRAME: usize = 64 * 1024;
/// Pings are echoed, so a big one is not answered.
pub const MAX_PING: usize = 256;

pub fn encode(kind: MessageType, payload: &[u8]) -> Vec<u8> {
    let length = (payload.len() + 1) as u32;
    let mut out = Vec::with_capacity(5 + payload.len());
    out.extend_from_slice(&length.to_be_bytes());
    out.push(kind as u8);
    out.extend_from_slice(payload);
    out
}

pub fn encode_json<T: Serialize>(kind: MessageType, value: &T) -> Vec<u8> {
    // Serializing these plain structs can't fail.
    encode(kind, &serde_json::to_vec(value).expect("JSON"))
}

/// Incremental decoder: append bytes as they arrive, pull complete frames out.
#[derive(Debug)]
pub struct FrameDecoder {
    buffer: Vec<u8>,
    read: usize,
    /// Frames larger than this end the connection. Small until the peer is known.
    pub limit: usize,
}

impl Default for FrameDecoder {
    fn default() -> Self {
        Self { buffer: Vec::new(), read: 0, limit: MAX_FRAME }
    }
}

impl FrameDecoder {
    pub fn new(limit: usize) -> Self {
        Self { limit, ..Self::default() }
    }

    pub fn append(&mut self, data: &[u8]) {
        self.buffer.extend_from_slice(data);
    }

    /// The next complete frame, or `None` if more bytes are needed.
    pub fn next_frame(&mut self) -> Result<Option<Frame>, WireError> {
        loop {
            let available = self.buffer.len() - self.read;
            if available < 4 {
                self.compact();
                return Ok(None);
            }
            let b = &self.buffer[self.read..];
            let length = u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize;
            if length < 1 {
                return Err(WireError::EmptyFrame);
            }
            if length > self.limit {
                return Err(WireError::FrameTooLarge(length));
            }
            if available < 4 + length {
                self.compact();
                return Ok(None);
            }
            let type_byte = b[4];
            let payload = b[5..4 + length].to_vec();
            self.read += 4 + length;
            match MessageType::from_u8(type_byte) {
                Some(kind) => return Ok(Some(Frame { kind, payload })),
                None => continue, // skipped, so newer peers can add messages
            }
        }
    }

    fn compact(&mut self) {
        if self.read > 0 {
            self.buffer.drain(..self.read);
            self.read = 0;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_length_type_payload() {
        assert_eq!(encode(MessageType::Ping, b"ab"), vec![0, 0, 0, 3, 16, b'a', b'b']);
        assert_eq!(encode(MessageType::RequestKeyframe, b""), vec![0, 0, 0, 1, 34]);
    }

    #[test]
    fn decodes_split_and_joined_frames() {
        let mut bytes = encode(MessageType::Hello, b"{}");
        bytes.extend(encode(MessageType::Pong, b"x"));
        let mut d = FrameDecoder::default();
        for chunk in bytes.chunks(3) {
            d.append(chunk);
        }
        assert_eq!(d.next_frame().unwrap(), Some(Frame { kind: MessageType::Hello, payload: b"{}".to_vec() }));
        assert_eq!(d.next_frame().unwrap(), Some(Frame { kind: MessageType::Pong, payload: b"x".to_vec() }));
        assert_eq!(d.next_frame().unwrap(), None);
    }

    #[test]
    fn waits_for_the_rest() {
        let bytes = encode(MessageType::Auth, b"12345");
        let mut d = FrameDecoder::default();
        d.append(&bytes[..6]);
        assert_eq!(d.next_frame().unwrap(), None);
        d.append(&bytes[6..]);
        assert_eq!(d.next_frame().unwrap().unwrap().payload, b"12345");
    }

    #[test]
    fn skips_unknown_types() {
        let mut bytes = vec![0, 0, 0, 2, 200, 9];
        bytes.extend(encode(MessageType::Ping, b"p"));
        let mut d = FrameDecoder::default();
        d.append(&bytes);
        assert_eq!(d.next_frame().unwrap().unwrap().kind, MessageType::Ping);
    }

    #[test]
    fn rejects_empty_and_oversized_frames() {
        let mut d = FrameDecoder::default();
        d.append(&[0, 0, 0, 0]);
        assert_eq!(d.next_frame(), Err(WireError::EmptyFrame));

        let mut d = FrameDecoder::new(MAX_UNKNOWN_PEER_FRAME);
        d.append(&((MAX_UNKNOWN_PEER_FRAME + 1) as u32).to_be_bytes());
        assert_eq!(d.next_frame(), Err(WireError::FrameTooLarge(MAX_UNKNOWN_PEER_FRAME + 1)));
    }

    #[test]
    fn every_known_type_round_trips() {
        for v in 0..=255u8 {
            if let Some(t) = MessageType::from_u8(v) {
                assert_eq!(t as u8, v);
            }
        }
    }
}

// SPDX-License-Identifier: Apache-2.0
//! Binary video payloads, as `Video.swift`:
//!
//! - `videoFormat`: `codec u8 | width u16 | height u16 | n u8 | (len u32 | parameter set)×n`,
//!   parameter sets without start codes (H.264: SPS, PPS).
//! - `videoFrame`: `pts µs u64 | flags u8 (bit0 keyframe) | NAL units, each with a 4-byte BE length`.
//!
//! Media Foundation emits Annex-B (start codes), so `annex_b_to_avcc` repacks it.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum VideoCodec {
    Hevc = 1,
    H264 = 2,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VideoFormat {
    pub codec: VideoCodec,
    pub width: u16,
    pub height: u16,
    pub parameter_sets: Vec<Vec<u8>>,
}

impl VideoFormat {
    pub fn encoded(&self) -> Vec<u8> {
        let mut d = vec![self.codec as u8];
        d.extend_from_slice(&self.width.to_be_bytes());
        d.extend_from_slice(&self.height.to_be_bytes());
        d.push(self.parameter_sets.len().min(255) as u8);
        for set in self.parameter_sets.iter().take(255) {
            d.extend_from_slice(&(set.len() as u32).to_be_bytes());
            d.extend_from_slice(set);
        }
        d
    }
}

pub fn encode_frame(pts_micros: u64, keyframe: bool, sample: &[u8]) -> Vec<u8> {
    let mut d = Vec::with_capacity(9 + sample.len());
    d.extend_from_slice(&pts_micros.to_be_bytes());
    d.push(keyframe as u8);
    d.extend_from_slice(sample);
    d
}

/// H.264 NAL unit types this host cares about.
pub mod nal {
    pub const IDR: u8 = 5;
    pub const SPS: u8 = 7;
    pub const PPS: u8 = 8;
    pub const AUD: u8 = 9;
}

/// Splits an Annex-B stream at its start codes (3 or 4 bytes) into NAL units.
pub fn split_annex_b(data: &[u8]) -> Vec<&[u8]> {
    let mut starts = Vec::new(); // (start code position, payload position)
    let mut i = 0;
    while i + 3 <= data.len() {
        if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            let at = if i > 0 && data[i - 1] == 0 { i - 1 } else { i };
            starts.push((at, i + 3));
            i += 3;
        } else {
            i += 1;
        }
    }
    let mut out = Vec::with_capacity(starts.len());
    for (k, &(_, from)) in starts.iter().enumerate() {
        let to = starts.get(k + 1).map_or(data.len(), |&(at, _)| at);
        if to > from {
            out.push(&data[from..to]);
        }
    }
    out
}

/// An encoded access unit, ready for `videoFrame`, plus the parameter sets it carried.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Repacked {
    pub sample: Vec<u8>,
    pub keyframe: bool,
    pub sps: Option<Vec<u8>>,
    pub pps: Option<Vec<u8>>,
}

/// Annex-B → 4-byte length-prefixed NAL units. SPS and PPS go to `videoFormat` instead,
/// and access unit delimiters are dropped.
pub fn annex_b_to_avcc(data: &[u8]) -> Repacked {
    let mut r = Repacked::default();
    for unit in split_annex_b(data) {
        match unit[0] & 0x1f {
            nal::SPS => r.sps = Some(unit.to_vec()),
            nal::PPS => r.pps = Some(unit.to_vec()),
            nal::AUD => {}
            t => {
                r.keyframe |= t == nal::IDR;
                r.sample.extend_from_slice(&(unit.len() as u32).to_be_bytes());
                r.sample.extend_from_slice(unit);
            }
        }
    }
    r
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn format_layout() {
        let f = VideoFormat {
            codec: VideoCodec::H264,
            width: 1920,
            height: 1080,
            parameter_sets: vec![vec![0x67, 1], vec![0x68]],
        };
        assert_eq!(f.encoded(), vec![2, 0x07, 0x80, 0x04, 0x38, 2, 0, 0, 0, 2, 0x67, 1, 0, 0, 0, 1, 0x68]);
    }

    #[test]
    fn frame_layout() {
        assert_eq!(encode_frame(0x0102, true, &[9]), vec![0, 0, 0, 0, 0, 0, 1, 2, 1, 9]);
    }

    #[test]
    fn repacks_annex_b() {
        let stream = [
            0, 0, 0, 1, 0x09, 0xf0, // AUD
            0, 0, 0, 1, 0x67, 0x42, 0x1f, // SPS
            0, 0, 1, 0x68, 0xce, // PPS (3-byte start code)
            0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00, // IDR slice, ends in a zero byte
        ];
        let r = annex_b_to_avcc(&stream);
        assert_eq!(r.sps, Some(vec![0x67, 0x42, 0x1f]));
        assert_eq!(r.pps, Some(vec![0x68, 0xce]));
        assert!(r.keyframe);
        assert_eq!(r.sample, vec![0, 0, 0, 4, 0x65, 0x88, 0x84, 0x00]);
    }

    #[test]
    fn non_idr_is_not_a_keyframe() {
        let r = annex_b_to_avcc(&[0, 0, 0, 1, 0x41, 0x9a, 0, 0, 1, 0x41, 0x9b]);
        assert!(!r.keyframe && r.sps.is_none());
        assert_eq!(r.sample, vec![0, 0, 0, 2, 0x41, 0x9a, 0, 0, 0, 2, 0x41, 0x9b]);
    }
}

// SPDX-License-Identifier: Apache-2.0
//! Turns an encoder's Annex-B output into the protocol's `videoFormat` and `videoFrame`.
//! `videoFormat` goes out before the first frame and again whenever SPS or PPS change (a new
//! size or profile). Frames before the first parameter sets can't be decoded, so they're held
//! back, never sent half-usable.

use crate::Out;
use open0_proto::video::{annex_b_to_avcc, encode_frame, nal, split_annex_b, VideoCodec, VideoFormat};
use open0_proto::MessageType;

#[derive(Default)]
pub struct H264Stream {
    sps: Option<Vec<u8>>,
    pps: Option<Vec<u8>>,
    sent: Option<VideoFormat>,
}

impl H264Stream {
    pub fn new() -> Self {
        Self::default()
    }

    /// Parameter sets the encoder reported out of band (Media Foundation's
    /// `MF_MT_MPEG_SEQUENCE_HEADER`, in Annex-B), for encoders that don't repeat them in band.
    pub fn set_sequence_header(&mut self, annex_b: &[u8]) {
        for unit in split_annex_b(annex_b) {
            match unit[0] & 0x1f {
                nal::SPS => self.sps = Some(unit.to_vec()),
                nal::PPS => self.pps = Some(unit.to_vec()),
                _ => {}
            }
        }
    }

    /// Sends one encoded access unit. Returns false once the session is gone.
    pub fn push(&mut self, annex_b: &[u8], pts_micros: u64, width: u32, height: u32, out: &Out) -> bool {
        let r = annex_b_to_avcc(annex_b);
        if r.sps.is_some() {
            self.sps = r.sps;
        }
        if r.pps.is_some() {
            self.pps = r.pps;
        }
        let (Some(sps), Some(pps)) = (&self.sps, &self.pps) else { return true };
        let format = VideoFormat {
            codec: VideoCodec::H264,
            width: width.min(u16::MAX as u32) as u16,
            height: height.min(u16::MAX as u32) as u16,
            parameter_sets: vec![sps.clone(), pps.clone()],
        };
        if self.sent.as_ref() != Some(&format) {
            // A decoder can only start on a keyframe after new parameter sets.
            if !r.keyframe {
                return true;
            }
            if !out(MessageType::VideoFormat, format.encoded()) {
                return false;
            }
            self.sent = Some(format);
        }
        if r.sample.is_empty() {
            return true;
        }
        out(MessageType::VideoFrame, encode_frame(pts_micros, r.keyframe, &r.sample))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    type Sent = Arc<Mutex<Vec<(MessageType, Vec<u8>)>>>;

    fn recorder() -> (Out, Sent) {
        let sent = Arc::new(Mutex::new(Vec::new()));
        let s = sent.clone();
        let out: Out = Arc::new(move |t, d| {
            s.lock().unwrap().push((t, d));
            true
        });
        (out, sent)
    }

    const SC: [u8; 4] = [0, 0, 0, 1];

    fn unit(bytes: &[u8]) -> Vec<u8> {
        let mut v = SC.to_vec();
        v.extend_from_slice(bytes);
        v
    }

    #[test]
    fn format_then_frames_and_again_on_change() {
        let (out, sent) = recorder();
        let mut s = H264Stream::new();
        // A P-frame before anything: held back.
        assert!(s.push(&unit(&[0x41, 1]), 0, 64, 48, &out));
        assert!(sent.lock().unwrap().is_empty());

        let idr = [unit(&[0x09, 0x10]), unit(&[0x67, 1, 2]), unit(&[0x68, 3]), unit(&[0x65, 7, 7])].concat();
        assert!(s.push(&idr, 1000, 64, 48, &out));
        assert!(s.push(&unit(&[0x41, 9]), 2000, 64, 48, &out));
        {
            let sent = sent.lock().unwrap();
            let kinds: Vec<_> = sent.iter().map(|(t, _)| *t).collect();
            assert_eq!(kinds, [MessageType::VideoFormat, MessageType::VideoFrame, MessageType::VideoFrame]);
            assert_eq!(sent[0].1, vec![2, 0, 64, 0, 48, 2, 0, 0, 0, 3, 0x67, 1, 2, 0, 0, 0, 2, 0x68, 3]);
            // pts 1000 µs, keyframe, one NAL unit of 3 bytes.
            assert_eq!(sent[1].1, vec![0, 0, 0, 0, 0, 0, 3, 0xE8, 1, 0, 0, 0, 3, 0x65, 7, 7]);
            assert_eq!(sent[2].1[8], 0);
        }

        // Same parameter sets with the next keyframe: no new format.
        let idr2 = [unit(&[0x67, 1, 2]), unit(&[0x68, 3]), unit(&[0x65, 8])].concat();
        assert!(s.push(&idr2, 3000, 64, 48, &out));
        assert_eq!(sent.lock().unwrap().len(), 4);
        // A new size: format again before the frame.
        let idr3 = [unit(&[0x67, 4]), unit(&[0x68, 5]), unit(&[0x65, 9])].concat();
        assert!(s.push(&idr3, 4000, 32, 24, &out));
        let sent = sent.lock().unwrap();
        assert_eq!(sent[4].0, MessageType::VideoFormat);
        assert_eq!(sent[5].0, MessageType::VideoFrame);
    }

    #[test]
    fn out_of_band_parameter_sets() {
        let (out, sent) = recorder();
        let mut s = H264Stream::new();
        s.set_sequence_header(&[unit(&[0x67, 1]), unit(&[0x68, 2])].concat());
        assert!(s.push(&unit(&[0x65, 3]), 0, 16, 16, &out));
        assert_eq!(sent.lock().unwrap().len(), 2);
    }

    #[test]
    fn stops_when_the_session_is_gone() {
        let out: Out = Arc::new(|_, _| false);
        let mut s = H264Stream::new();
        assert!(!s.push(&[unit(&[0x67, 1]), unit(&[0x68, 2]), unit(&[0x65, 3])].concat(), 0, 16, 16, &out));
    }
}

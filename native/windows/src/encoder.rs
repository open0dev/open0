// SPDX-License-Identifier: Apache-2.0
//! H.264 with Media Foundation's software encoder (`CLSID_MSH264EncoderMFT`): NV12 in, Annex-B
//! out, one frame at a time. Low-latency mode, constant bitrate, Baseline profile (no B-frames,
//! so every frame comes out as soon as it goes in). A hardware encoder is a later step: those
//! are asynchronous and want GPU surfaces.
//!
//! Windows "N" editions have no Media Foundation until the Media Feature Pack is installed;
//! `new` fails there and the session shows no picture.

use open0_host::pixels::VideoConfig;
use std::mem::ManuallyDrop;
use windows::core::{Interface, GUID};
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::{CoCreateInstance, CLSCTX_INPROC_SERVER};
use windows::Win32::System::Variant::VARIANT;

/// One encoded access unit.
pub struct Encoded {
    pub annex_b: Vec<u8>,
    /// Presentation time in microseconds.
    pub pts_micros: u64,
}

pub struct Encoder {
    transform: IMFTransform,
    codec: ICodecAPI,
    pub config: VideoConfig,
    /// The sequence header from the output type, if the encoder gave one.
    pub sequence_header: Option<Vec<u8>>,
}

/// Starts Media Foundation for this process (once).
pub fn startup() -> windows::core::Result<()> {
    unsafe { MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET) }
}

fn packed(high: u32, low: u32) -> u64 {
    ((high as u64) << 32) | low as u64
}

fn set_u32(codec: &ICodecAPI, key: &GUID, value: u32) {
    // Best effort: an encoder that doesn't know a property keeps its default.
    let _ = unsafe { codec.SetValue(key, &VARIANT::from(value)) };
}

impl Encoder {
    pub fn new(config: VideoConfig) -> windows::core::Result<Self> {
        unsafe {
            let transform: IMFTransform = CoCreateInstance(&CLSID_MSH264EncoderMFT, None, CLSCTX_INPROC_SERVER)?;
            let codec: ICodecAPI = transform.cast()?;
            // These must be set before the media types.
            set_u32(&codec, &CODECAPI_AVEncCommonRateControlMode, eAVEncCommonRateControlMode_CBR.0 as u32);
            set_u32(&codec, &CODECAPI_AVEncCommonMeanBitRate, config.bitrate);
            let _ = codec.SetValue(&CODECAPI_AVLowLatencyMode, &VARIANT::from(true));
            set_u32(&codec, &CODECAPI_AVEncMPVGOPSize, config.fps * 10);
            set_u32(&codec, &CODECAPI_AVEncMPVDefaultBPictureCount, 0);

            let output = MFCreateMediaType()?;
            output.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            output.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_H264)?;
            output.SetUINT32(&MF_MT_AVG_BITRATE, config.bitrate)?;
            output.SetUINT64(&MF_MT_FRAME_SIZE, packed(config.width, config.height))?;
            output.SetUINT64(&MF_MT_FRAME_RATE, packed(config.fps, 1))?;
            output.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, packed(1, 1))?;
            output.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            output.SetUINT32(&MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base.0 as u32)?;
            output.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
            output.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
            transform.SetOutputType(0, &output, 0)?;

            let input = MFCreateMediaType()?;
            input.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            input.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12)?;
            input.SetUINT64(&MF_MT_FRAME_SIZE, packed(config.width, config.height))?;
            input.SetUINT64(&MF_MT_FRAME_RATE, packed(config.fps, 1))?;
            input.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, packed(1, 1))?;
            input.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            input.SetUINT32(&MF_MT_DEFAULT_STRIDE, config.width)?;
            input.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
            input.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
            transform.SetInputType(0, &input, 0)?;

            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;
            let mut encoder = Encoder { transform, codec, config, sequence_header: None };
            encoder.read_sequence_header();
            Ok(encoder)
        }
    }

    fn read_sequence_header(&mut self) {
        unsafe {
            let Ok(current) = self.transform.GetOutputCurrentType(0) else { return };
            let Ok(size) = current.GetBlobSize(&MF_MT_MPEG_SEQUENCE_HEADER) else { return };
            let mut blob = vec![0u8; size as usize];
            if current.GetBlob(&MF_MT_MPEG_SEQUENCE_HEADER, &mut blob, None).is_ok() {
                self.sequence_header = Some(blob);
            }
        }
    }

    /// Makes the next frame a keyframe.
    pub fn force_keyframe(&self) {
        set_u32(&self.codec, &CODECAPI_AVEncVideoForceKeyFrame, 1);
    }

    /// Encodes one NV12 frame (`width * height * 3 / 2` bytes) and returns what came out.
    pub fn encode(&mut self, nv12: &[u8], pts_micros: u64) -> windows::core::Result<Vec<Encoded>> {
        unsafe {
            let buffer = MFCreateMemoryBuffer(nv12.len() as u32)?;
            let mut ptr = std::ptr::null_mut();
            buffer.Lock(&mut ptr, None, None)?;
            std::ptr::copy_nonoverlapping(nv12.as_ptr(), ptr, nv12.len());
            buffer.Unlock()?;
            buffer.SetCurrentLength(nv12.len() as u32)?;
            let sample = MFCreateSample()?;
            sample.AddBuffer(&buffer)?;
            sample.SetSampleTime(pts_micros as i64 * 10)?;
            sample.SetSampleDuration(10_000_000 / self.config.fps.max(1) as i64)?;

            let mut out = Vec::new();
            if let Err(e) = self.transform.ProcessInput(0, &sample, 0) {
                if e.code() != MF_E_NOTACCEPTING {
                    return Err(e);
                }
                // Full: take what's ready, then try once more.
                self.drain(&mut out)?;
                self.transform.ProcessInput(0, &sample, 0)?;
            }
            self.drain(&mut out)?;
            Ok(out)
        }
    }

    fn drain(&mut self, out: &mut Vec<Encoded>) -> windows::core::Result<()> {
        unsafe {
            loop {
                let info = self.transform.GetOutputStreamInfo(0)?;
                let provides = info.dwFlags
                    & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES.0) as u32
                    != 0;
                let sample = if provides {
                    None
                } else {
                    let s = MFCreateSample()?;
                    s.AddBuffer(&MFCreateMemoryBuffer(info.cbSize.max(1 << 20))?)?;
                    Some(s)
                };
                let mut buffers = [MFT_OUTPUT_DATA_BUFFER {
                    dwStreamID: 0,
                    pSample: ManuallyDrop::new(sample),
                    dwStatus: 0,
                    pEvents: ManuallyDrop::new(None),
                }];
                let mut status = 0;
                let result = self.transform.ProcessOutput(0, &mut buffers, &mut status);
                let sample = ManuallyDrop::take(&mut buffers[0].pSample);
                drop(ManuallyDrop::take(&mut buffers[0].pEvents));
                match result {
                    Ok(()) => {}
                    Err(e) if e.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => return Ok(()),
                    Err(e) if e.code() == MF_E_TRANSFORM_STREAM_CHANGE => {
                        let t = self.transform.GetOutputAvailableType(0, 0)?;
                        self.transform.SetOutputType(0, &t, 0)?;
                        self.read_sequence_header();
                        continue;
                    }
                    Err(e) => return Err(e),
                }
                let Some(sample) = sample else { continue };
                let pts = sample.GetSampleTime().unwrap_or(0).max(0) as u64 / 10;
                let buffer = sample.ConvertToContiguousBuffer()?;
                let mut ptr = std::ptr::null_mut();
                let mut len = 0;
                buffer.Lock(&mut ptr, None, Some(&mut len))?;
                let annex_b = std::slice::from_raw_parts(ptr, len as usize).to_vec();
                buffer.Unlock()?;
                out.push(Encoded { annex_b, pts_micros: pts });
            }
        }
    }
}

impl Drop for Encoder {
    fn drop(&mut self) {
        unsafe {
            let _ = self.transform.ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
            let _ = self.transform.ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        }
    }
}

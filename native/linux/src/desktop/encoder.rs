// SPDX-License-Identifier: Apache-2.0
//! H.264 with OpenH264, Cisco's binary, loaded at run time. Cisco pays the H.264 patent
//! royalties only for the binaries it builds and serves, so Open0 never builds OpenH264 itself:
//! it uses the distribution's package (Fedora ships Cisco's build) or the one `open0
//! get-openh264` downloads from Cisco and checks against Cisco's published SHA-256.
//!
//! Constrained Baseline (no B-frames, so a frame comes out as soon as it goes in), constant
//! bitrate, screen content mode, BT.709 signalled in the stream.

use open0_host::pixels::VideoConfig;
use openh264::encoder::{
    BitRate, Encoder as H264, EncoderConfig, FrameRate, IntraFramePeriod, Profile, RateControlMode, SpsPpsStrategy,
    UsageType, VuiConfig,
};
use openh264::formats::YUVSlices;
use openh264::OpenH264API;
use std::io;
use std::path::{Path, PathBuf};

/// Cisco's builds that `open0 get-openh264` downloads, with Cisco's SHA-256 for each.
pub const CISCO_VERSION: &str = "2.6.0";
pub fn cisco_file() -> Option<(&'static str, &'static str)> {
    match std::env::consts::ARCH {
        "x86_64" => {
            Some(("libopenh264-2.6.0-linux64.8.so", "2f0cde7c6a6abcf5cae76942894ea42897fa677bce4ed6c91a24dd1b041d5f04"))
        }
        "aarch64" => Some((
            "libopenh264-2.6.0-linux-arm64.8.so",
            "12e7b33623667cdab0e575170c147b1b36eadb77d0d2aa7ceb5afd3e58902140",
        )),
        _ => None,
    }
}

/// Where `open0 get-openh264` puts it: `~/.local/share/open0/`.
pub fn download_dir() -> Option<PathBuf> {
    let data = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/share")))?;
    Some(data.join("open0"))
}

/// Places to look, in order. The distribution's `.so.8` is OpenH264 2.6 or 2.7, the interface
/// these bindings speak; older ones (`.so.7` and before) aren't loaded.
fn candidates() -> Vec<PathBuf> {
    let mut v = Vec::new();
    if let Some(p) = std::env::var_os("OPEN0_OPENH264") {
        v.push(PathBuf::from(p));
    }
    if let (Some(dir), Some((file, _))) = (download_dir(), cisco_file()) {
        v.push(dir.join(file));
    }
    if let Some(dir) = std::env::current_exe().ok().and_then(|e| e.parent().map(Path::to_path_buf)) {
        if let Some((file, _)) = cisco_file() {
            v.push(dir.join(file));
        }
        v.push(dir.join("libopenh264.so.8"));
    }
    for dir in ["/usr/lib/x86_64-linux-gnu", "/usr/lib/aarch64-linux-gnu", "/usr/lib64", "/usr/lib", "/usr/local/lib"] {
        v.push(Path::new(dir).join("libopenh264.so.8"));
    }
    v
}

/// Loads OpenH264. Cisco's own files are checked against their hashes; the distribution's
/// `.so.8` is trusted as the package manager installed it.
pub fn load() -> io::Result<OpenH264API> {
    #[cfg(feature = "openh264-source")]
    if std::env::var_os("OPEN0_OPENH264").is_some_and(|v| v == "source") {
        return Ok(OpenH264API::from_source());
    }
    let mut tried = Vec::new();
    for path in candidates() {
        if !path.exists() {
            continue;
        }
        let checked = OpenH264API::from_blob_path(&path);
        let api = match checked {
            Ok(api) => Ok(api),
            Err(_) if path.file_name().is_some_and(|n| n == "libopenh264.so.8") => {
                // SAFETY: a `.so.8` exports the 2.6/2.7 interface these bindings were made for.
                unsafe { OpenH264API::from_blob_path_unchecked(&path) }
            }
            Err(e) => Err(e),
        };
        match api {
            Ok(api) => return Ok(api),
            Err(e) => tried.push(format!("{}: {e}", path.display())),
        }
    }
    let why = if tried.is_empty() { "not installed".to_string() } else { tried.join("; ") };
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        format!("OpenH264 {why}. Install your distribution's openh264 package, or run `open0 get-openh264`"),
    ))
}

pub struct Encoder {
    h264: H264,
    width: u32,
    height: u32,
    i420: Vec<u8>,
}

impl Encoder {
    pub fn new(api: OpenH264API, config: VideoConfig) -> io::Result<Encoder> {
        let c = EncoderConfig::new()
            .usage_type(UsageType::ScreenContentRealTime)
            .profile(Profile::Baseline)
            .rate_control_mode(RateControlMode::Bitrate)
            .bitrate(BitRate::from_bps(config.bitrate))
            .max_frame_rate(FrameRate::from_hz(config.fps as f32))
            .skip_frames(true)
            .sps_pps_strategy(SpsPpsStrategy::ConstantId)
            .intra_frame_period(IntraFramePeriod::from_num_frames(0))
            .num_threads(2)
            .vui(VuiConfig::bt709());
        let h264 = H264::with_api_config(api, c).map_err(|e| io::Error::other(e.to_string()))?;
        Ok(Encoder { h264, width: config.width, height: config.height, i420: Vec::new() })
    }

    pub fn force_keyframe(&mut self) {
        self.h264.force_intra_frame();
    }

    /// One NV12 picture (`pixels::bgra_to_nv12`) in, Annex-B out (empty when the encoder skipped it).
    pub fn encode(&mut self, nv12: &[u8]) -> io::Result<Vec<u8>> {
        let (w, h) = (self.width as usize, self.height as usize);
        let y_len = w * h;
        let c_len = y_len / 4;
        // NV12 → I420: the chroma plane is U and V interleaved.
        self.i420.resize(y_len + 2 * c_len, 0);
        self.i420[..y_len].copy_from_slice(&nv12[..y_len]);
        let (u, v) = self.i420[y_len..].split_at_mut(c_len);
        let (pairs, _) = nv12[y_len..y_len + 2 * c_len].as_chunks::<2>();
        for (i, [cu, cv]) in pairs.iter().enumerate() {
            u[i] = *cu;
            v[i] = *cv;
        }
        let (y, rest) = self.i420.split_at(y_len);
        let (u, v) = rest.split_at(c_len);
        let source = YUVSlices::new((y, u, v), (w, h), (w, w / 2, w / 2));
        let bits = self.h264.encode(&source).map_err(|e| io::Error::other(e.to_string()))?;
        Ok(bits.to_vec())
    }
}

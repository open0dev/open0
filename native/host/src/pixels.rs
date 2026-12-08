// SPDX-License-Identifier: Apache-2.0
//! Platform-free picture work for hosts that encode on the CPU: picking a size and bitrate for
//! a quality level, drawing the pointer into a captured frame, and turning BGRA into the NV12
//! that H.264 encoders take (BT.709, limited range, scaled down by area averaging so text stays
//! readable).

use open0_proto::QualityLevel;

/// What the encoder should make for one quality level.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VideoConfig {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub bitrate: u32,
}

/// Sizes and rates for a CPU encoder. The Mac's are higher because it encodes in hardware.
pub fn video_config(level: QualityLevel, source_width: u32, source_height: u32) -> VideoConfig {
    let (max_width, fps, bitrate) = match level {
        QualityLevel::High => (1920, 30, 8_000_000),
        QualityLevel::Balanced => (1600, 30, 4_000_000),
        QualityLevel::Low => (1280, 20, 1_500_000),
    };
    let (width, height) = scaled_size(source_width, source_height, max_width);
    VideoConfig { width, height, fps, bitrate }
}

/// `width`×`height` scaled to fit `max_width` (and as tall as wide, for portrait screens),
/// keeping the aspect ratio, with even sides for 4:2:0.
pub fn scaled_size(width: u32, height: u32, max_width: u32) -> (u32, u32) {
    let (width, height) = (width.max(2), height.max(2));
    let longest = width.max(height);
    let (w, h) = if longest > max_width {
        let scale = max_width as f64 / longest as f64;
        ((width as f64 * scale).round() as u32, (height as f64 * scale).round() as u32)
    } else {
        (width, height)
    };
    ((w & !1).max(2), (h & !1).max(2))
}

/// A BGRA picture with rows `stride` bytes apart.
#[derive(Clone, Copy, Debug)]
pub struct Bgra<'a> {
    pub data: &'a [u8],
    pub width: u32,
    pub height: u32,
    pub stride: usize,
}

/// A pointer image, as Windows hands it over (`DXGI_OUTDUPL_POINTER_SHAPE_TYPE`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CursorShape {
    /// BGRA with straight alpha.
    Color { width: u32, height: u32, pitch: usize, data: Vec<u8> },
    /// BGRA where alpha 0 means "replace" and 0xFF means "XOR with the screen".
    MaskedColor { width: u32, height: u32, pitch: usize, data: Vec<u8> },
    /// 1 bit per pixel: an AND mask (the first `height` rows), then an XOR mask.
    Monochrome { width: u32, height: u32, pitch: usize, data: Vec<u8> },
}

/// Draws `shape` with its top left at (`x`, `y`) into a BGRA buffer, clipped to it.
pub fn draw_cursor(buf: &mut [u8], width: u32, height: u32, stride: usize, shape: &CursorShape, x: i32, y: i32) {
    let (sw, sh) = match shape {
        CursorShape::Color { width, height, .. }
        | CursorShape::MaskedColor { width, height, .. }
        | CursorShape::Monochrome { width, height, .. } => (*width as i32, *height as i32),
    };
    for row in 0..sh {
        let ty = y + row;
        if ty < 0 || ty >= height as i32 {
            continue;
        }
        for col in 0..sw {
            let tx = x + col;
            if tx < 0 || tx >= width as i32 {
                continue;
            }
            let at = ty as usize * stride + tx as usize * 4;
            let Some(px) = buf.get_mut(at..at + 4) else { continue };
            match shape {
                CursorShape::Color { pitch, data, .. } => {
                    let s = row as usize * pitch + col as usize * 4;
                    let Some(c) = data.get(s..s + 4) else { continue };
                    let a = c[3] as u32;
                    for i in 0..3 {
                        px[i] = ((c[i] as u32 * a + px[i] as u32 * (255 - a) + 127) / 255) as u8;
                    }
                }
                CursorShape::MaskedColor { pitch, data, .. } => {
                    let s = row as usize * pitch + col as usize * 4;
                    let Some(c) = data.get(s..s + 4) else { continue };
                    if c[3] == 0 {
                        px[..3].copy_from_slice(&c[..3]);
                    } else {
                        for i in 0..3 {
                            px[i] ^= c[i];
                        }
                    }
                }
                CursorShape::Monochrome { pitch, data, height: h, .. } => {
                    let bit = |r: usize| data.get(r * pitch + col as usize / 8).map(|b| b >> (7 - col % 8) & 1);
                    let (Some(and), Some(xor)) = (bit(row as usize), bit(row as usize + *h as usize)) else { continue };
                    for v in px[..3].iter_mut() {
                        if and == 0 {
                            *v = 0;
                        }
                        if xor == 1 {
                            *v ^= 0xFF;
                        }
                    }
                }
            }
        }
    }
}

/// For each output index, the source range `[from, to)` it averages.
fn spans(source: u32, target: u32) -> Vec<(usize, usize)> {
    (0..target as u64)
        .map(|i| {
            let from = (i * source as u64 / target as u64) as usize;
            let to = (((i + 1) * source as u64).div_ceil(target as u64) as usize).max(from + 1);
            (from, to.min(source as usize))
        })
        .collect()
}

/// BGRA → NV12 (`width`×`height` Y plane, then interleaved half-size UV) at the given even size,
/// written into `out`.
pub fn bgra_to_nv12(src: &Bgra, width: u32, height: u32, out: &mut Vec<u8>) {
    let (w, h) = (width as usize, height as usize);
    // Scaled RGB first (3 bytes a pixel), then Y per pixel and UV per 2×2 block.
    let mut rgb = vec![0u8; w * h * 3];
    let same = src.width == width && src.height == height;
    let (xs, ys) = (spans(src.width, width), spans(src.height, height));
    for (ty, &(y0, y1)) in ys.iter().enumerate() {
        for (tx, &(x0, x1)) in xs.iter().enumerate() {
            let (mut b, mut g, mut r, mut n) = (0u32, 0u32, 0u32, 0u32);
            if same {
                let s = ty * src.stride + tx * 4;
                if let Some(p) = src.data.get(s..s + 3) {
                    (b, g, r, n) = (p[0] as u32, p[1] as u32, p[2] as u32, 1);
                }
            } else {
                for sy in y0..y1 {
                    let row = sy * src.stride;
                    for sx in x0..x1 {
                        if let Some(p) = src.data.get(row + sx * 4..row + sx * 4 + 3) {
                            b += p[0] as u32;
                            g += p[1] as u32;
                            r += p[2] as u32;
                            n += 1;
                        }
                    }
                }
            }
            let n = n.max(1);
            let d = (ty * w + tx) * 3;
            rgb[d] = ((r + n / 2) / n) as u8;
            rgb[d + 1] = ((g + n / 2) / n) as u8;
            rgb[d + 2] = ((b + n / 2) / n) as u8;
        }
    }

    out.clear();
    out.resize(w * h + w * (h / 2), 0);
    let (y_plane, uv_plane) = out.split_at_mut(w * h);
    for (i, p) in rgb.as_chunks::<3>().0.iter().enumerate() {
        let (r, g, b) = (p[0] as i32, p[1] as i32, p[2] as i32);
        y_plane[i] = (16 + ((47 * r + 157 * g + 16 * b + 128) >> 8)).clamp(16, 235) as u8;
    }
    for by in 0..h / 2 {
        for bx in 0..w / 2 {
            let (mut r, mut g, mut b) = (0i32, 0i32, 0i32);
            for (dy, dx) in [(0, 0), (0, 1), (1, 0), (1, 1)] {
                let p = ((by * 2 + dy) * w + bx * 2 + dx) * 3;
                r += rgb[p] as i32;
                g += rgb[p + 1] as i32;
                b += rgb[p + 2] as i32;
            }
            let (r, g, b) = ((r + 2) / 4, (g + 2) / 4, (b + 2) / 4);
            let u = 128 + ((-26 * r - 87 * g + 112 * b + 128) >> 8);
            let v = 128 + ((112 * r - 102 * g - 10 * b + 128) >> 8);
            uv_plane[by * w + bx * 2] = u.clamp(16, 240) as u8;
            uv_plane[by * w + bx * 2 + 1] = v.clamp(16, 240) as u8;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn solid(w: u32, h: u32, bgra: [u8; 4]) -> Vec<u8> {
        bgra.iter().copied().cycle().take((w * h * 4) as usize).collect()
    }

    fn nv12(data: &[u8], w: u32, h: u32, ow: u32, oh: u32) -> Vec<u8> {
        let mut out = Vec::new();
        bgra_to_nv12(&Bgra { data, width: w, height: h, stride: w as usize * 4 }, ow, oh, &mut out);
        out
    }

    #[test]
    fn sizes_are_even_and_fit() {
        assert_eq!(scaled_size(1920, 1080, 1920), (1920, 1080));
        assert_eq!(scaled_size(2560, 1440, 1920), (1920, 1080));
        assert_eq!(scaled_size(1366, 768, 1920), (1366, 768));
        assert_eq!(scaled_size(1365, 767, 1920), (1364, 766));
        assert_eq!(scaled_size(1080, 1920, 1280), (720, 1280)); // portrait
        assert_eq!(scaled_size(0, 0, 1280), (2, 2));
        let c = video_config(QualityLevel::Low, 3840, 2160);
        assert_eq!((c.width, c.height, c.fps), (1280, 720, 20));
    }

    #[test]
    fn black_white_and_colors() {
        // BT.709 limited: black 16/128/128, white 235/128/128.
        let out = nv12(&solid(4, 2, [0, 0, 0, 255]), 4, 2, 4, 2);
        assert_eq!(out, vec![16, 16, 16, 16, 16, 16, 16, 16, 128, 128, 128, 128]);
        let out = nv12(&solid(4, 2, [255, 255, 255, 255]), 4, 2, 4, 2);
        assert!(out[..8].iter().all(|&y| y == 235), "{out:?}");
        assert!(out[8..].iter().all(|&c| (127..=129).contains(&c)), "{out:?}");
        // Pure red: Y ≈ 63, U ≈ 102, V ≈ 240.
        let out = nv12(&solid(2, 2, [0, 0, 255, 255]), 2, 2, 2, 2);
        assert!((62..=64).contains(&out[0]) && (101..=103).contains(&out[4]) && out[5] >= 238, "{out:?}");
    }

    #[test]
    fn downscaling_averages() {
        // Alternating black and white columns average to mid grey at half width.
        let mut data = Vec::new();
        for _ in 0..4 {
            for x in 0..8 {
                let v = if x % 2 == 0 { 0 } else { 255 };
                data.extend_from_slice(&[v, v, v, 255]);
            }
        }
        let out = nv12(&data, 8, 4, 4, 2);
        assert!(out[..8].iter().all(|&y| (124..=127).contains(&y)), "{out:?}");
    }

    #[test]
    fn stride_padding_is_skipped() {
        // 2×2 white picture in rows of 16 bytes with red padding.
        let mut data = Vec::new();
        for _ in 0..2 {
            data.extend_from_slice(&[255, 255, 255, 255, 255, 255, 255, 255]);
            data.extend_from_slice(&[0, 0, 255, 255, 0, 0, 255, 255]);
        }
        let mut out = Vec::new();
        bgra_to_nv12(&Bgra { data: &data, width: 2, height: 2, stride: 16 }, 2, 2, &mut out);
        assert!(out[..4].iter().all(|&y| y == 235), "{out:?}");
    }

    #[test]
    fn cursor_shapes_draw_and_clip() {
        let mut buf = solid(4, 4, [100, 100, 100, 255]);
        // An opaque 2×2 red arrow half off the left edge, and a transparent pixel.
        let shape = CursorShape::Color {
            width: 2,
            height: 2,
            pitch: 8,
            data: vec![0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 0, 255, 255],
        };
        draw_cursor(&mut buf, 4, 4, 16, &shape, -1, 0);
        assert_eq!(&buf[0..4], &[0, 0, 255, 255]); // (0,0) ← shape (1,0)
        assert_eq!(&buf[16..20], &[0, 0, 255, 255]); // (0,1) ← shape (1,1)
        assert_eq!(&buf[4..8], &[100, 100, 100, 255]); // untouched

        // Monochrome: AND 0 + XOR 1 is white; AND 1 + XOR 1 inverts; AND 1 + XOR 0 leaves it.
        let mut buf = solid(3, 1, [100, 100, 100, 255]);
        let mono = CursorShape::Monochrome { width: 3, height: 1, pitch: 1, data: vec![0b0110_0000, 0b1100_0000] };
        draw_cursor(&mut buf, 3, 1, 12, &mono, 0, 0);
        assert_eq!(&buf[0..3], &[255, 255, 255]);
        assert_eq!(&buf[4..7], &[155, 155, 155]);
        assert_eq!(&buf[8..11], &[100, 100, 100]);

        // Masked color: alpha 0 replaces, alpha 0xFF XORs.
        let mut buf = solid(2, 1, [0x0F, 0x0F, 0x0F, 255]);
        let masked =
            CursorShape::MaskedColor { width: 2, height: 1, pitch: 8, data: vec![1, 2, 3, 0, 0xFF, 0xFF, 0xFF, 0xFF] };
        draw_cursor(&mut buf, 2, 1, 8, &masked, 0, 0);
        assert_eq!(&buf[0..3], &[1, 2, 3]);
        assert_eq!(&buf[4..7], &[0xF0, 0xF0, 0xF0]);
    }
}

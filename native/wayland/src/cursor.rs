// SPDX-License-Identifier: Apache-2.0
//! The pointer PipeWire describes beside each picture (`spa_meta_cursor`), so the helper can draw
//! it, or leave it out while the device draws its own.

use open0_host::pixels::{self, CursorShape};
use pipewire::spa::sys as spa_sys;
use std::mem::size_of;

/// The largest pointer picture asked for, in pixels each way.
const MAX_SIDE: usize = 384;

/// Room for the pointer and a picture of `side` pixels each way.
pub const fn meta_size(side: usize) -> usize {
    size_of::<spa_sys::spa_meta_cursor>() + size_of::<spa_sys::spa_meta_bitmap>() + side * side * 4
}

pub const META_SIZE: (usize, usize, usize) = (meta_size(64), meta_size(1), meta_size(MAX_SIDE));

/// Where the pointer is and what it looks like.
#[derive(Clone, Debug, PartialEq)]
pub struct Pointer {
    /// On this screen. Compositors say "no pointer" when it is on another one.
    present: bool,
    at: (i32, i32),
    hotspot: (i32, i32),
    shape: Option<CursorShape>,
    /// False while the device draws its own.
    pub shown: bool,
}

impl Default for Pointer {
    fn default() -> Self {
        Pointer { present: false, at: (0, 0), hotspot: (0, 0), shape: None, shown: true }
    }
}

fn u32_at(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_ne_bytes(b.get(at..at.checked_add(4)?)?.try_into().ok()?))
}

fn i32_at(b: &[u8], at: usize) -> Option<i32> {
    u32_at(b, at).map(|v| v as i32)
}

impl Pointer {
    /// Takes in one `spa_meta_cursor` with the bitmap behind it. True if the picture changes.
    pub fn update(&mut self, meta: &[u8]) -> bool {
        let before = self.clone();
        if self.read(meta).is_none() {
            *self = before;
            return false;
        }
        *self != before && self.shown && (self.visible() || before.visible())
    }

    fn visible(&self) -> bool {
        self.present && self.shape.is_some()
    }

    /// spa_meta_cursor: id, flags, position x y, hotspot x y, bitmap offset.
    fn read(&mut self, meta: &[u8]) -> Option<()> {
        self.present = u32_at(meta, 0)? != 0;
        if !self.present {
            return Some(());
        }
        self.at = (i32_at(meta, 8)?, i32_at(meta, 12)?);
        let bitmap = u32_at(meta, 24)? as usize;
        if bitmap < size_of::<spa_sys::spa_meta_cursor>() {
            return Some(()); // moved, same look
        }
        self.hotspot = (i32_at(meta, 16)?, i32_at(meta, 20)?);
        self.shape = shape(meta.get(bitmap..)?);
        Some(())
    }

    pub fn draw(&self, pic: &mut [u8], width: u32, height: u32) {
        let (true, true, Some(shape)) = (self.shown, self.present, &self.shape) else { return };
        let (x, y) = (self.at.0.saturating_sub(self.hotspot.0), self.at.1.saturating_sub(self.hotspot.1));
        // Far off the picture there is nothing to draw (and no sums to overflow).
        let near = |v: i32, side: u32| v > -(1 << 16) && i64::from(v) < i64::from(side);
        if near(x, width) && near(y, height) {
            pixels::draw_cursor(pic, width, height, width as usize * 4, shape, x, y);
        }
    }
}

/// spa_meta_bitmap: format, width, height, stride, offset of the pixels, which have their alpha
/// multiplied in. None is an invisible pointer (or one in a format we don't know).
fn shape(bitmap: &[u8]) -> Option<CursorShape> {
    let format = u32_at(bitmap, 0)?;
    let (width, height) = (u32_at(bitmap, 4)?, u32_at(bitmap, 8)?);
    let stride = usize::try_from(i32_at(bitmap, 12)?).ok()?;
    let offset = u32_at(bitmap, 16)? as usize;
    let row = width as usize * 4;
    if width == 0 || height == 0 || width > 1024 || height > 1024 || stride < row {
        return None;
    }
    if offset < size_of::<spa_sys::spa_meta_bitmap>() {
        return None;
    }
    // Where blue, green, red and alpha are.
    let order: [usize; 4] = match format {
        spa_sys::SPA_VIDEO_FORMAT_BGRA => [0, 1, 2, 3],
        spa_sys::SPA_VIDEO_FORMAT_RGBA => [2, 1, 0, 3],
        spa_sys::SPA_VIDEO_FORMAT_ARGB => [3, 2, 1, 0],
        spa_sys::SPA_VIDEO_FORMAT_ABGR => [1, 2, 3, 0],
        _ => return None,
    };
    let mut data = Vec::with_capacity(row * height as usize);
    for y in 0..height as usize {
        let at = offset.checked_add(y.checked_mul(stride)?)?;
        for px in bitmap.get(at..at.checked_add(row)?)?.as_chunks::<4>().0 {
            let a = px[order[3]] as u32;
            let straight = |c: u8| (c as u32 * 255 + a / 2).checked_div(a).unwrap_or(0).min(255) as u8;
            data.extend([straight(px[order[0]]), straight(px[order[1]]), straight(px[order[2]]), a as u8]);
        }
    }
    Some(CursorShape::Color { width, height, pitch: row, data })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A 1x1 pointer with its hotspot at (1, 0).
    fn meta(id: u32, x: i32, y: i32, bitmap: Option<(u32, u32, [u8; 4])>) -> Vec<u8> {
        let mut m = Vec::new();
        let offset = if bitmap.is_some() { 28 } else { 0 };
        for v in [id as i32, 0, x, y, 1, 0, offset] {
            m.extend(v.to_ne_bytes());
        }
        if let Some((format, side, px)) = bitmap {
            for v in [format, side, side, 4 * side, 20] {
                m.extend(v.to_ne_bytes());
            }
            m.extend(px);
        }
        m
    }

    fn pixel(p: &Pointer, x: usize) -> [u8; 4] {
        let mut pic = vec![0u8; 4 * 4 * 2];
        p.draw(&mut pic, 4, 2);
        pic[x * 4..x * 4 + 4].try_into().unwrap()
    }

    #[test]
    fn follows_hides_and_comes_back() {
        let mut p = Pointer::default();
        assert!(p.update(&meta(1, 2, 0, Some((spa_sys::SPA_VIDEO_FORMAT_RGBA, 1, [200, 100, 50, 255])))));
        assert_eq!(pixel(&p, 1), [50, 100, 200, 0], "drawn from its hotspot, as BGRA");
        assert!(p.update(&meta(1, 3, 0, None)), "a move keeps the look");
        assert_eq!((pixel(&p, 1), pixel(&p, 2)), ([0; 4], [50, 100, 200, 0]));
        assert!(!p.update(&meta(1, 3, 0, None)), "nothing new");

        p.shown = false;
        assert_eq!(pixel(&p, 2), [0; 4]);
        assert!(!p.update(&meta(1, 2, 0, None)), "a hidden pointer changes no picture");
        p.shown = true;
        assert_eq!(pixel(&p, 1), [50, 100, 200, 0], "back where it is now");

        assert!(p.update(&meta(0, 0, 0, None)), "gone to another screen");
        assert_eq!(pixel(&p, 1), [0; 4]);
    }

    #[test]
    fn premultiplied_colours_become_straight() {
        let mut p = Pointer::default();
        p.update(&meta(1, 1, 0, Some((spa_sys::SPA_VIDEO_FORMAT_BGRA, 1, [64, 0, 128, 128]))));
        let Some(CursorShape::Color { data, .. }) = &p.shape else { panic!("no shape") };
        assert_eq!(data, &[128, 0, 255, 128]);
    }

    #[test]
    fn bad_sizes_draw_nothing() {
        let mut p = Pointer::default();
        for len in 0..meta(1, 0, 0, Some((spa_sys::SPA_VIDEO_FORMAT_BGRA, 1, [9; 4]))).len() {
            p.update(&meta(1, 0, 0, Some((spa_sys::SPA_VIDEO_FORMAT_BGRA, 1, [9; 4])))[..len]);
            assert_eq!(p.shape, None);
        }
        // Says 900 x 900, holds one pixel.
        p.update(&meta(1, 0, 0, Some((spa_sys::SPA_VIDEO_FORMAT_BGRA, 900, [9; 4]))));
        assert_eq!(p.shape, None);
        p.update(&meta(1, i32::MIN, i32::MAX, Some((spa_sys::SPA_VIDEO_FORMAT_BGRA, 1, [9; 4]))));
        pixel(&p, 0);
    }
}
